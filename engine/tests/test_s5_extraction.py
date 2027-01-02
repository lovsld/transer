"""S5 第 2 项：边解压边计数，超限立即停止；不信任压缩包里声明的大小；
跳过符号链接、硬链接和特殊文件。

旧写法：extractall / copyfileobj 先把东西全部落盘，之后才按 getsize
检查额度——声明 1 KB、实际解出 10 MB 的压缩包照样写满 10 MB；
zip 里的符号链接被当成普通文件转出来。

测试用小额度（1 MB）与小文件：10 MB 的是压缩前的内容（zip 本身
十几 KB），不写满磁盘、不访问外网。
"""
import os
import struct
import sys
import tarfile
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine.converters.archive import Budget, archive  # noqa: E402
from notch_engine.registry import Cancelled  # noqa: E402

CHUNK = 64 * 1024


def _noop(frac):
    pass


def _patch_uncompressed_size(zip_path, entry_name, new_size):
    """把中央目录里该条目的「未压缩大小」改成 new_size——声明与实际
    脱节，用来钉住「按实际写入字节计数，不信声明」。"""
    with open(zip_path, "rb") as f:
        data = bytearray(f.read())
    idx = 0
    while True:
        idx = data.find(b"PK\x01\x02", idx)
        if idx < 0:
            raise AssertionError("central directory entry not found")
        # 中央目录记录：签名 4 + 创建/需要版本 4 + flags 2 + method 2 +
        # time 2 + date 2 + crc 4 + comp 4 + uncomp 4 → 未压缩大小在 +24。
        # 用文件名长度（+28）跳过名字找到目标条目。
        name_len = struct.unpack("<H", data[idx + 28:idx + 30])[0]
        # 文件名在 +46；先读出来比对。
        name = bytes(data[idx + 46:idx + 46 + name_len]).decode()
        if name == entry_name:
            struct.pack_into("<I", data, idx + 24, new_size)
            break
        idx += 46 + name_len
    with open(zip_path, "wb") as f:
        f.write(data)


class StreamingExtractionTests(unittest.TestCase):
    def test_tiny_declared_huge_member_stops_at_budget_plus_one_block(self):
        # 10 MB 的零（deflate 后 zip 本身十几 KB）；额度 1 MB。
        # 旧写法：extractall 先写满 10 MB，再按 getsize 跳过（consumed=0）。
        # 新写法：边写边计数——磁盘写入不超过上限加一个读写块。
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "bomb.zip")
            with zipfile.ZipFile(zp, "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr("big.txt", b"\0" * (10 * 1024 * 1024))
            budget = Budget(max_total=1024 * 1024)
            out = archive(zp, {"_budget": budget}, _noop)
            self.assertGreater(budget.consumed, 0, "解压必须真的按字节计费")
            self.assertLessEqual(budget.consumed, 1024 * 1024 + CHUNK,
                                 "磁盘写入不超过上限加一个读写块")
            self.assertEqual(out.count("--- big.txt ---"), 0,
                             "被截停的成员不得当作完整内容转出")
            self.assertIn("skip", out, "停止必须写明原因")

    def test_declared_size_lies_both_ways(self):
        # (a) 包只有十几 KB、实际解出 10 MB：按包/声明的大小做预算会
        #     以为装得下——按实际写入字节计数才截得住。（zipfile 自己的
        #     CRC 框架容不下「声明比实际小」的改写，所以这一向用诚实的
        #     deflate 包：压缩声明 ≈ 十几 KB，内容 10 MB。）
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "lie-small.zip")
            with zipfile.ZipFile(zp, "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr("big.txt", b"\0" * (10 * 1024 * 1024))
            self.assertLess(os.path.getsize(zp), 1024 * 1024,
                            "压缩包本身远小于额度——按包大小做预算会放行")
            budget = Budget(max_total=1024 * 1024)
            out = archive(zp, {"_budget": budget}, _noop)
            self.assertLessEqual(budget.consumed, 1024 * 1024 + CHUNK,
                                 "声明 1 KB 不能让实际 10 MB 免费落盘")
            self.assertEqual(out.count("--- big.txt ---"), 0)

        # (b) 声明 50 MB、实际 1 KB：不得因为声明被跳过。
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "lie-big.zip")
            with zipfile.ZipFile(zp, "w", zipfile.ZIP_STORED) as z:
                z.writestr("small.txt", b"TINYBODY")
            _patch_uncompressed_size(zp, "small.txt", 50 * 1024 * 1024)
            budget = Budget(max_total=1024 * 1024)
            out = archive(zp, {"_budget": budget}, _noop)
            self.assertIn("TINYBODY", out,
                          "实际只有 1 KB——声明 50 MB 不得把它挡在外面")

    def test_zip_symlink_member_skipped(self):
        # 旧写法：extractall 把符号链接当普通文件落盘（内容是目标路径），
        # 照样转出来。新写法：跳过并写明原因。
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "links.zip")
            with zipfile.ZipFile(zp, "w", zipfile.ZIP_STORED) as z:
                z.writestr("real.txt", "REALBODY")
                zi = zipfile.ZipInfo("link.txt")
                zi.external_attr = (0o120777 & 0xFFFF) << 16   # S_IFLNK
                z.writestr(zi, "/nonexistent-target-xyz")
            out = archive(zp, {}, _noop)
            self.assertIn("REALBODY", out, "普通成员照常转出")
            self.assertNotIn("/nonexistent-target-xyz", out,
                             "符号链接的目标路径字符串不得被当内容转出")
            self.assertIn("symlink", out, "跳过必须写明原因")

    def test_tar_symlink_hardlink_and_special_skipped_with_notes(self):
        with tempfile.TemporaryDirectory() as d:
            tp = os.path.join(d, "links.tar")
            with tarfile.open(tp, "w") as t:
                info = tarfile.TarInfo("regular.txt")
                body = b"REGBODY"
                info.size = len(body)
                t.addfile(info, __import__("io").BytesIO(body))
                sym = tarfile.TarInfo("sym.txt")
                sym.type = tarfile.SYMTYPE
                sym.linkname = "regular.txt"
                t.addfile(sym)
                hard = tarfile.TarInfo("hard.txt")
                hard.type = tarfile.LNKTYPE
                hard.linkname = "regular.txt"
                t.addfile(hard)
                fifo = tarfile.TarInfo("fifo.txt")
                fifo.type = tarfile.FIFOTYPE
                t.addfile(fifo)
            out = archive(tp, {}, _noop)
            self.assertIn("REGBODY", out, "普通成员照常转出")
            self.assertIn("symlink", out, "符号链接跳过必须写明原因")
            self.assertIn("hardlink", out, "硬链接跳过必须写明原因")
            self.assertIn("special", out, "特殊文件跳过必须写明原因")

    def test_gz_bomb_counted_during_copy(self):
        # 10 MB 的重复文本压成几十 KB 的 .gz；额度 1 MB。
        # 旧写法：copyfileobj 先写满 10 MB，再按 getsize 跳过（consumed=0）。
        # 内容用重复文本而不是纯零：纯零的第一块会被 tarfile.is_tarfile
        # 当成「空 tar」截走（旧代码同样的分支顺序，gz 分支对纯零是死路）。
        import gzip
        with tempfile.TemporaryDirectory() as d:
            gp = os.path.join(d, "bomb.gz")
            with gzip.open(gp, "wb") as f:
                f.write(b"S5GZBOMB" * (10 * 1024 * 1024 // 8))
            self.assertFalse(tarfile.is_tarfile(gp), "前置：必须走 gz 分支")
            budget = Budget(max_total=1024 * 1024)
            out = archive(gp, {"_budget": budget}, _noop)
            self.assertGreater(budget.consumed, 0, "解压必须真的按字节计费")
            self.assertLessEqual(budget.consumed, 1024 * 1024 + CHUNK)
            self.assertIn("skip", out, "截停必须写明原因")

    def test_cancel_during_extraction_raises_cancelled(self):
        # 取消不是失败：解到一半取消 → Cancelled（不是 ConverterError），
        # 临时目录由 finally 清掉。
        import threading
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "bomb.zip")
            with zipfile.ZipFile(zp, "w", zipfile.ZIP_DEFLATED) as z:
                z.writestr("big.txt", b"\0" * (4 * 1024 * 1024))
            cancel = threading.Event()
            cancel.set()   # 开解之前就取消
            try:
                archive(zp, {"_cancel": cancel}, _noop)
                self.fail("应当抛出 Cancelled")
            except Cancelled:
                pass


if __name__ == "__main__":
    unittest.main()