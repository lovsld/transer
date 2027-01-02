"""S5 评审第 1 轮必改 2：文件数上限在解压时计数、超限立即停；跳过说明
合并或限量。

旧写法：文件数只在解压完后的 _recurse 里计——零字节/极小条目的压缩包
先全部落盘（每个条目不耗字节额度），然后每个超额条目各输出一行跳过
说明：三千个条目的包输出两千多行 "[skip: ...]"。

要求：解压时计数、超限立即停；停止后的成员合并成一行。zip 与 tar
都测，几千个条目、零字节内容——不写满磁盘、不访问外网。
"""
import io
import os
import shutil
import sys
import tarfile
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine.converters.archive import Budget, archive  # noqa: E402


def _noop(frac):
    pass


class ManyTinyEntriesTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.d, ignore_errors=True)

    def _zip(self, name, count, size=0):
        p = os.path.join(self.d, name)
        with zipfile.ZipFile(p, "w", zipfile.ZIP_STORED) as z:
            for i in range(count):
                z.writestr(f"sub/f{i:05d}.txt", b"x" * size)
        return p

    def _tar(self, name, count, size=0):
        p = os.path.join(self.d, name)
        with tarfile.open(p, "w") as t:
            for i in range(count):
                ti = tarfile.TarInfo(f"sub/f{i:05d}.txt")
                data = b"x" * size
                ti.size = len(data)
                t.addfile(ti, io.BytesIO(data))
        return p

    def _assert_file_budget_enforced(self, path, count=3000, quota=100):
        budget = Budget(max_files=quota)
        out = archive(path, {"_budget": budget}, _noop)
        self.assertEqual(budget.files, quota,
                         "解压到文件数额度就必须停（解压时计数）")
        self.assertEqual(out.count("--- sub/f"), quota,
                         "转出的内容段恰好等于额度")
        self.assertIn("file count budget", out, "停止必须写明原因")
        self.assertEqual(out.count("[skip:"), 2,
                         "1 行点名 + 1 行合并——不是几千行："
                         f"{out.count('[skip:')}")
        self.assertIn(f"{count - quota - 1} more members", out,
                      "合并行必须写明还剩多少个")

    def test_zip_thousands_of_zero_byte_entries(self):
        self._assert_file_budget_enforced(self._zip("tiny.zip", 3000, 0))

    def test_tar_thousands_of_zero_byte_entries(self):
        self._assert_file_budget_enforced(self._tar("tiny.tar", 3000, 0))

    def test_size_exhaustion_notes_merge_too(self):
        # 字节额度用尽同样合并：500 个 1 KB 文件、额度 5000 B——
        # 前 4 个整出（4096 B），第 5 个截停（点名），其余 495 个合并。
        zp = self._zip("bytes.zip", 500, 1024)
        budget = Budget(max_total=5000, max_files=100000)
        out = archive(zp, {"_budget": budget}, _noop)
        self.assertEqual(out.count("--- sub/f"), 4, "恰好 4 个整出")
        self.assertEqual(out.count("[skip:"), 2,
                         "1 行点名 + 1 行合并，不是 496 行")
        self.assertIn("size budget exhausted", out)
        self.assertIn("495 more members", out)


if __name__ == "__main__":
    unittest.main()