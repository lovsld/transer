"""S5 第 3 项：被跳过的内容在结果里写明原因，用压缩包内的相对路径——
不要写临时目录的完整路径。

旧写法：_recurse 的跳过/失败行用成员的临时目录全路径
（/tmp/notchdrop_arch_XXXX/sub/thing.zzz），用户看不出它来自压缩包里
的哪个文件；失败行里嵌套转换器抛出的错误还带着临时路径。
"""
import os
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine.converters.archive import Budget, archive  # noqa: E402


def _noop(frac):
    pass


class RelativePathTests(unittest.TestCase):
    def test_unknown_type_line_is_relative(self):
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "a.zip")
            with zipfile.ZipFile(zp, "w", zipfile.ZIP_STORED) as z:
                z.writestr("ok.txt", "OKBODY")
                z.writestr("sub/thing.zzz", "UNKNOWN")
            out = archive(zp, {}, _noop)
            self.assertIn("OKBODY", out, "普通成员照常转出")
            self.assertIn("unknown type sub/thing.zzz", out,
                          "未知类型的跳过行必须用包内相对路径")
            self.assertNotIn("notchdrop_arch_", out,
                             "结果里不得出现临时目录路径")

    def test_file_count_line_is_relative(self):
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "many.zip")
            with zipfile.ZipFile(zp, "w", zipfile.ZIP_STORED) as z:
                for i in range(6):
                    z.writestr(f"sub/f{i}.txt", f"FILE{i}".encode())
            budget = Budget(max_files=3)
            out = archive(zp, {"_budget": budget}, _noop)
            # 评审第 1 轮必改 2 之后，文件数跳过行由解压处产出、用统一的
            # 「— 」格式——相对路径点名的要求不变。
            self.assertIn("[skip: sub/f3.txt — file count budget]", out,
                          "文件数超限的跳过行必须用包内相对路径")
            self.assertIn("2 more members", out)
            self.assertNotIn("notchdrop_arch_", out)

    def test_max_depth_line_is_relative(self):
        # 5 层：level1.zip（顶层，深度 0）→ level2.zip（深度 1，打开）→
        # level3.zip（深度 2，打开）→ level4.zip（深度 3 的容器成员 →
        # 跳过行点名它，相对路径）→ level5.txt 不得出现。
        with tempfile.TemporaryDirectory() as d:
            cur = os.path.join(d, "level5.txt")
            with open(cur, "wb") as f:
                f.write(b"DEEP5")
            for lvl in range(4, 0, -1):
                zp = os.path.join(d, f"level{lvl}.zip")
                inner = (f"level{lvl + 1}.txt" if lvl == 4
                         else f"level{lvl + 1}.zip")
                with zipfile.ZipFile(zp, "w", zipfile.ZIP_STORED) as z:
                    z.write(cur, inner)
                cur = zp
            out = archive(cur, {}, _noop)   # MAX_DEPTH = 3
            self.assertIn("level4.zip at max depth", out,
                          "深度停止的跳过行必须用包内相对路径点名")
            self.assertNotIn("DEEP5", out, "第 5 层内容不得出现")
            self.assertNotIn("notchdrop_arch_", out)

    def test_fail_line_is_relative_and_sanitized(self):
        # 成员 inner.zip 内容根本不是压缩包 → 嵌套转换器抛
        # ConverterError("unsupported archive: <临时路径>")。
        # 失败行用相对路径点名，且错误文字里的临时路径也要洗掉。
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "wrap.zip")
            with zipfile.ZipFile(zp, "w", zipfile.ZIP_STORED) as z:
                z.writestr("inner.zip", b"not a zip at all")
            out = archive(zp, {}, _noop)
            self.assertIn("[fail: inner.zip:", out,
                          "失败行必须用包内相对路径点名")
            self.assertNotIn("notchdrop_arch_", out,
                             "失败行里的临时路径必须洗掉")


if __name__ == "__main__":
    unittest.main()