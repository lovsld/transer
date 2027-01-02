"""S5 第 1 项：一份共用的额度（总字节、文件数、深度）贯穿整个嵌套转换。

旧写法的三个缺陷（PLAN 第 6 节「先知道这些」）：
- archive() 调 _recurse 时总是从 0 开始，深度限制不生效——8 层嵌套全部转完；
- 每层 archive() 自建 budget = [MAX_TOTAL]——嵌套包每层重新获得完整额度；
- 邮件附件每个都新建 [MAX_TOTAL]——与外层不共用。

测试全部用小额度与小文件（几十到几百字节），不生成大文件、不访问外网。
"""
import os
import sys
import tempfile
import unittest
import zipfile

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine.converters.archive import Budget, archive, mail  # noqa: E402


def _noop(frac):
    pass


def _zip(path, entries):
    """entries: [(name, bytes)]，STORED 让尺寸可算。"""
    with zipfile.ZipFile(path, "w", zipfile.ZIP_STORED) as z:
        for name, data in entries:
            z.writestr(name, data)


class QuotaObjectTests(unittest.TestCase):
    """额度对象本身：字节、文件数、深度三项都在里面，可注入。"""

    def test_budget_defaults_and_charge(self):
        b = Budget(max_total=100, max_files=2)
        self.assertEqual(b.remaining, 100)
        self.assertTrue(b.charge(60))
        self.assertEqual(b.remaining, 40)
        self.assertFalse(b.charge(50), "超出剩余额度必须拒绝")
        self.assertEqual(b.remaining, 40, "被拒绝的计费不得扣减")
        self.assertTrue(b.charge_file())
        self.assertTrue(b.charge_file())
        self.assertFalse(b.charge_file(), "文件数额度用尽必须拒绝")

    def test_budget_defaults_match_module_limits(self):
        b = Budget()
        self.assertEqual(b.max_total, 200 * 1024 * 1024)
        self.assertGreater(b.max_files, 0)
        self.assertGreaterEqual(b.max_depth, 1)


class SharedBudgetTests(unittest.TestCase):
    """嵌套包与邮件附件共用同一份额度。"""

    def test_nested_archive_shares_the_outer_budget(self):
        with tempfile.TemporaryDirectory() as d:
            inner = os.path.join(d, "inner.zip")
            _zip(inner, [("c.txt", b"c" * 300)])
            inner_size = os.path.getsize(inner)
            outer = os.path.join(d, "outer.zip")
            _zip(outer, [("a.txt", b"a" * 500),
                         ("inner.zip", open(inner, "rb").read())])
            # 额度 = a.txt(500) + inner.zip(实际大小) 刚好装下，
            # 内层 c.txt(300) 装不下——旧写法内层自建满额度，c.txt 会转出。
            budget = Budget(max_total=500 + inner_size + 100)
            out = archive(outer, {"_budget": budget}, _noop)
            self.assertIn("a" * 50, out, "a.txt 必须转出")
            self.assertNotIn("c" * 50, out,
                             "内层 c.txt 必须因共用额度耗尽被跳过（旧写法会转出）")
            self.assertIn("skip", out, "跳过必须写明原因")

    def test_eight_level_nesting_stops_at_max_depth(self):
        # level8.txt 包在 level7.zip … 包在 level1.zip 里，共 8 层；
        # 每层 zip 还带一个自己的标记文件 mark{k}.txt。
        with tempfile.TemporaryDirectory() as d:
            cur = os.path.join(d, "level8.txt")
            with open(cur, "wb") as f:
                f.write(b"DEEP" + b"8" * 40)
            for lvl in range(7, 0, -1):
                zp = os.path.join(d, f"level{lvl}.zip")
                inner_name = (f"level{lvl + 1}.txt" if lvl == 7
                              else f"level{lvl + 1}.zip")
                with zipfile.ZipFile(zp, "w", zipfile.ZIP_STORED) as z:
                    z.write(cur, inner_name)
                    if lvl < 8:
                        z.writestr(f"mark{lvl}.txt", f"MARK{lvl}".encode())
                cur = zp
            out = archive(cur, {}, _noop)   # 默认 MAX_DEPTH = 3
            # 第 3 层是最深被处理的层：mark1/2/3（第 1、2、3 层的内容）
            # 都转出；第 4 层的 level4.zip 被跳过并写明原因；第 4–8 层
            # 的内容（MARK4–8、DEEP8）不得出现。旧写法深度不传播，
            # 8 层全部转完。
            for lvl in (1, 2, 3):
                self.assertIn(f"MARK{lvl}", out, f"第 {lvl} 层内容必须转出")
            for lvl in (4, 5, 6, 7, 8):
                self.assertNotIn(f"MARK{lvl}", out, f"第 {lvl} 层不得出现")
            self.assertNotIn("DEEP", out,
                             "8 层嵌套应在第 3 层停止，第 8 层内容不得出现")
            self.assertIn("max depth", out, "停止的原因必须写进结果")
            self.assertIn("level4.zip", out, "被跳过的那一层必须点名")

    def test_file_count_quota(self):
        with tempfile.TemporaryDirectory() as d:
            zp = os.path.join(d, "many.zip")
            _zip(zp, [(f"f{i}.txt", f"FILE{i}".encode()) for i in range(6)])
            budget = Budget(max_files=3)
            out = archive(zp, {"_budget": budget}, _noop)
            for i in range(3):
                self.assertIn(f"FILE{i}", out, f"前 3 个文件必须转出：f{i}")
            self.assertIn("file count", out, "文件数超限必须写明原因")
            # 评审第 1 轮必改 2 之后：1 行点名 + 1 行合并，不再每成员一行。
            self.assertEqual(out.count("[skip:"), 2,
                             "1 行点名 + 1 行合并")
            self.assertIn("2 more members", out)

    def test_mail_attachments_share_the_budget(self):
        # 一封 .eml 带两个 500 字节的附件；额度 900——第一个装得下，
        # 第二个装不下。旧写法每个附件自建满额度，两个都会转出。
        att = b"a" * 500
        eml = (
            b"From: a@b.test\nSubject: quota\nMIME-Version: 1.0\n"
            b"Content-Type: multipart/mixed; boundary=\"B\"\n\n"
            b"--B\nContent-Type: text/plain\n\nbody text\n\n"
            b"--B\nContent-Type: text/plain\n"
            b"Content-Disposition: attachment; filename=\"att1.txt\"\n\n"
            + att + b"\n\n"
            b"--B\nContent-Type: text/plain\n"
            b"Content-Disposition: attachment; filename=\"att2.txt\"\n\n"
            + att + b"\n\n"
            b"--B--\n"
        )
        with tempfile.TemporaryDirectory() as d:
            p = os.path.join(d, "m.eml")
            with open(p, "wb") as f:
                f.write(eml)
            budget = Budget(max_total=900)
            out = mail(p, {"_budget": budget}, _noop)
            self.assertIn("body text", out, "邮件正文必须转出")
            self.assertEqual(out.count("--- att1.txt ---"), 1,
                             "第一个附件必须转出")
            # 被跳过的成员仍带标题行（内容是跳过说明）——按内容判定：
            # att1 的 500 个 a 只出现一份；旧写法两个附件都转出。
            self.assertEqual(out.count("a" * 400), 1,
                             "第二个附件因共用额度耗尽被跳过（旧写法两个都转出）")
            self.assertIn("skip", out, "第二个附件必须写明跳过原因")

    def test_mail_inside_archive_shares_too(self):
        # 压缩包里的邮件、邮件里的附件，全部共用外层额度。
        att = b"z" * 400
        eml = (
            b"From: a@b.test\nSubject: deep\nMIME-Version: 1.0\n"
            b"Content-Type: multipart/mixed; boundary=\"B\"\n\n"
            b"--B\nContent-Type: text/plain\n\ninner body\n\n"
            b"--B\nContent-Type: text/plain\n"
            b"Content-Disposition: attachment; filename=\"att.txt\"\n\n"
            + att + b"\n\n"
            b"--B--\n"
        )
        with tempfile.TemporaryDirectory() as d:
            mp = os.path.join(d, "m.eml")
            with open(mp, "wb") as f:
                f.write(eml)
            zp = os.path.join(d, "wrap.zip")
            _zip(zp, [("m.eml", eml)])
            budget = Budget(max_total=os.path.getsize(zp) + 100)
            out = archive(zp, {"_budget": budget}, _noop)
            # zip 本身已花掉几乎全部额度 → 邮件附件装不下 → 跳过有原因。
            self.assertIn("skip", out)


if __name__ == "__main__":
    unittest.main()