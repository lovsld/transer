"""S5 第 6 项：统一的外部命令执行函数——响应取消和超时、结束整个进程组。
替换各转换器里直接的 subprocess.run。

旧写法的缺陷：取消到不了正在跑的命令（yt-dlp 启动的 ffmpeg 等子进程
活过任务本身）；pandoc/ffmpeg/pdftotext 没有超时；杀掉直接子进程后
孙进程还在跑。验收：转写到一半取消，2 秒内没有残留子进程和临时目录。

假命令是临时目录里的脚本；不访问外网。
"""
import glob
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import wave

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine import proc  # noqa: E402
from notch_engine.registry import Cancelled, ConverterError  # noqa: E402


def _alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


class ProcRunnerTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.d, ignore_errors=True)

    def _script(self, name, body):
        p = os.path.join(self.d, name)
        with open(p, "w") as f:
            f.write("#!/bin/bash\n" + body)
        os.chmod(p, 0o755)
        return p

    def _pidfile_script(self, name):
        """跑一个 300 秒的睡眠，并把自己和睡眠子进程的 pid 写进文件。"""
        pidfile = os.path.join(self.d, name + ".pids")
        script = self._script(name, (
            f'echo $$ > "{pidfile}"\n'
            f'sleep 300 &\n'
            f'echo $! >> "{pidfile}"\n'
            f'wait\n'))
        return script, pidfile

    def _assert_all_dead(self, pidfile, seconds=2.0):
        deadline = time.time() + seconds
        pids = []
        while time.time() < deadline:
            try:
                pids = [int(l) for l in open(pidfile).read().split() if l.strip()]
            except (FileNotFoundError, ValueError):
                pids = []
            if pids and not any(_alive(p) for p in pids):
                return
            time.sleep(0.05)
        for p in pids:
            self.assertFalse(_alive(p), f"pid {p} 在取消/超时后仍存活")

    def test_normal_completion_returns_output(self):
        r = proc.run(["/bin/echo", "hello"])
        self.assertEqual(r.returncode, 0)
        self.assertEqual(r.stdout.strip(), "hello")

    def test_large_output_does_not_deadlock(self):
        # 管道缓冲区（64 KB）装不下也不许卡死——旧写法换成轮询后
        # 不读管道就会死锁，这条钉住「边跑边收」。
        script = self._script("big.sh", "for i in $(seq 1 4000); do echo line$i; done\n")
        r = proc.run([script])
        self.assertEqual(r.returncode, 0)
        self.assertEqual(len(r.stdout.splitlines()), 4000)

    def test_nonzero_returncode_is_returned_not_raised(self):
        s = self._script("exit3.sh", "exit 3\n")
        r = proc.run([s])
        self.assertEqual(r.returncode, 3)

    def test_timeout_kills_group_and_errors(self):
        script, pidfile = self._pidfile_script("slow.sh")
        t0 = time.time()
        with self.assertRaises(ConverterError) as cm:
            proc.run([script], timeout=1)
        self.assertIn("timed out", str(cm.exception))
        self.assertLess(time.time() - t0, 6)
        self._assert_all_dead(pidfile)

    def test_cancel_kills_group(self):
        script, pidfile = self._pidfile_script("slow2.sh")
        cancel = threading.Event()
        result = {}

        def run():
            try:
                proc.run([script], cancel=cancel)
                result["kind"] = "done"
            except Cancelled:
                result["kind"] = "cancelled"

        th = threading.Thread(target=run)
        th.start()
        time.sleep(0.4)
        cancel.set()
        th.join(timeout=6)
        self.assertEqual(result.get("kind"), "cancelled",
                         "取消必须让运行中的命令以 Cancelled 收场")
        self._assert_all_dead(pidfile)


class CancelMidTranscriptionTests(unittest.TestCase):
    """验收：转写到一半取消，2 秒内没有残留子进程和临时目录。"""

    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.bin = os.path.join(self.d, "bin")
        os.makedirs(self.bin)
        self.pids = os.path.join(self.d, "whisper.pids")
        # 假 whisper-cli：睡 300 秒，带一个睡眠子进程（模拟 yt-dlp→ffmpeg
        # 那样的孙进程），两个 pid 都记下来。
        with open(os.path.join(self.bin, "whisper-cli"), "w") as f:
            f.write("#!/bin/bash\n"
                    f'echo $$ > "{self.pids}"\n'
                    f'sleep 300 &\n'
                    f'echo $! >> "{self.pids}"\n'
                    f'wait\n')
        os.chmod(os.path.join(self.bin, "whisper-cli"), 0o755)
        with open(os.path.join(self.bin, "ffmpeg"), "w") as f:
            f.write('#!/bin/bash\nout="${@: -1}"\necho "RIFFfakeWAVE" > "$out"\n')
        os.chmod(os.path.join(self.bin, "ffmpeg"), 0o755)
        self.model = os.path.join(self.d, "model.bin")
        with open(self.model, "wb") as f:
            f.write(b"fake")
        self.src = os.path.join(self.d, "src.wav")
        with wave.open(self.src, "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(16000)
            w.writeframes(b"\0\0" * 1600)
        self._saved = {k: os.environ.get(k) for k in
                       ("PATH", "NOTCH_WHISPER_MODEL", "S5_TEST_PIDS")}
        os.environ["PATH"] = self.bin + os.pathsep + (self._saved["PATH"] or "")
        os.environ["NOTCH_WHISPER_MODEL"] = self.model
        os.environ["S5_TEST_PIDS"] = self.pids

    def tearDown(self):
        for k, v in self._saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.d, ignore_errors=True)

    def test_cancel_leaves_no_process_and_no_temp_wav(self):
        from notch_engine.converters import av
        tmpdir = tempfile.gettempdir()
        before = set(glob.glob(os.path.join(tmpdir, "notchdrop_*.wav")))
        cancel = threading.Event()
        result = {}

        def run():
            try:
                av.audio(self.src, {"_cancel": cancel}, lambda f: None)
                result["kind"] = "done"
            except Cancelled:
                result["kind"] = "cancelled"

        th = threading.Thread(target=run)
        th.start()
        # 等转写真的开始（whisper 的 pid 文件出现），再取消。
        deadline = time.time() + 5
        while time.time() < deadline and not os.path.exists(self.pids):
            time.sleep(0.05)
        self.assertTrue(os.path.exists(self.pids), "转写没有开始")
        time.sleep(0.2)
        cancel.set()
        th.join(timeout=6)
        self.assertEqual(result.get("kind"), "cancelled")
        # 2 秒内：子进程（含睡眠的孙进程）全死。
        pids = [int(l) for l in open(self.pids).read().split() if l.strip()]
        self.assertTrue(pids)
        deadline = time.time() + 2.0
        while time.time() < deadline and any(_alive(p) for p in pids):
            time.sleep(0.05)
        for p in pids:
            self.assertFalse(_alive(p), f"pid {p} 取消后仍存活")
        # 2 秒内：临时 wav 不残留（audio 的 finally 清掉）。
        deadline = time.time() + 2.0
        while time.time() < deadline:
            leftovers = set(glob.glob(os.path.join(tmpdir, "notchdrop_*.wav"))) - before
            if not leftovers:
                break
            time.sleep(0.05)
        leftovers = set(glob.glob(os.path.join(tmpdir, "notchdrop_*.wav"))) - before
        self.assertFalse(leftovers, f"临时 wav 残留：{leftovers}")


class NoDirectSubprocessRunTests(unittest.TestCase):
    """结构钉子：三个转换器模块里不再有直接的 subprocess.run。"""

    def test_converters_use_the_shared_runner(self):
        root = os.path.join(os.path.dirname(__file__), "..", "notch_engine", "converters")
        for name in ("media.py", "av.py", "archive.py"):
            src = open(os.path.join(root, name)).read()
            self.assertNotIn("subprocess.run(", src,
                             f"{name} 还有直接的 subprocess.run——改走 proc.run")


if __name__ == "__main__":
    unittest.main()