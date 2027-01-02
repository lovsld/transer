"""S5 第 7 项：在线视频字幕按「视频原语言 → 中 → 日 → 英」选择。

旧写法：按文件名排序取第一个（sorted(vtts)[0]）。yt-dlp 的文件名里
en 排在 ja、zh 前面——中文视频只要带英文自动字幕，取到的就是英文。

视频原语言来自 yt-dlp 的 --print "%(language)s"（同一次调用，不多跑
网络）；每个 vtt 的语言从它的 Language 头解析。视频语言拿不到时按
中 → 日 → 英。一个 vtt 都没有 → 照旧走音频转写。

假 yt-dlp 是临时目录里的脚本（按环境变量剧本写 vtt/打印语言），
假 whisper/ffmpeg 同 S5 第 5/6 项的写法——不访问外网。
"""
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import wave

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

from notch_engine.converters import av  # noqa: E402


def _noop(frac):
    pass


class SubtitlePickTests(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.bin = os.path.join(self.d, "bin")
        os.makedirs(self.bin)
        self.argv_file = os.path.join(self.d, "ytdlp-argv.txt")
        # 假 yt-dlp：从 -o 参数推导输出目录（online() 传的是它自己的
        # tmpd），字幕调用按剧本写 vtt 并打印视频语言，音频调用写 wav。
        # S5 评审第 1 轮必改 1：真 yt-dlp 里 --print 隐含 --simulate，
        # 没有 --no-simulate 时 --write-subs 被跳过（本机 2026.12.12
        # 离线实测：0 个 vtt；加 --no-simulate 写出 zh 和 en）。假脚本
        # 模拟这个行为：带 --print 而没有 --no-simulate → 只打印语言、
        # 不写字幕——产品代码漏掉 --no-simulate 时，字幕测试会退到
        # 音频转写路径而变红。
        with open(os.path.join(self.bin, "yt-dlp"), "w") as f:
            f.write("#!/bin/bash\n"
                    'echo "$@" >> "$S5_TEST_ARGV_FILE"\n'
                    'out=""; prev=""\n'
                    'for a in "$@"; do [ "$prev" = "-o" ] && out="$a"; prev="$a"; done\n'
                    'outdir="$(dirname "$out")"\n'
                    'if [[ "$*" == *"--skip-download"* ]]; then\n'
                    '  if [[ "$*" == *"--print"* && "$*" != *"--no-simulate"* ]]; then\n'
                    '    printf \'%s\\n\' "$S5_TEST_FAKE_LANG"\n'
                    '    exit 0\n'
                    '  fi\n'
                    '  IFS="," read -ra langs <<< "$S5_TEST_FAKE_SUBS"\n'
                    '  for l in "${langs[@]}"; do\n'
                    '    [ -z "$l" ] && continue\n'
                    '    if [ -n "$S5_TEST_FAKE_NOHDR" ]; then\n'
                    '      printf \'WEBVTT\\n\\n00:00.000 --> 00:01.000\\n%s subtitle line\\n\' "$l" > "$outdir/sub.$l.vtt"\n'
                    '    else\n'
                    '      printf \'WEBVTT\\n\\nLanguage: %s\\n\\n00:00.000 --> 00:01.000\\n%s subtitle line\\n\' "$l" "$l" > "$outdir/sub.$l.vtt"\n'
                    '    fi\n'
                    '  done\n'
                    '  printf \'%s\\n\' "$S5_TEST_FAKE_LANG"\n'
                    '  exit 0\n'
                    'fi\n'
                    'echo "RIFFfake" > "$out"\n'
                    'exit 0\n')
        os.chmod(os.path.join(self.bin, "yt-dlp"), 0o755)
        with open(os.path.join(self.bin, "whisper-cli"), "w") as f:
            f.write("#!/bin/bash\necho \"whispered\"\n")
        os.chmod(os.path.join(self.bin, "whisper-cli"), 0o755)
        with open(os.path.join(self.bin, "ffmpeg"), "w") as f:
            f.write('#!/bin/bash\nout="${@: -1}"\necho "RIFFfake" > "$out"\n')
        os.chmod(os.path.join(self.bin, "ffmpeg"), 0o755)
        self.model = os.path.join(self.d, "model.bin")
        with open(self.model, "wb") as f:
            f.write(b"fake")
        self.src = os.path.join(self.d, "src.mp4")
        with wave.open(os.path.join(self.d, "x.wav"), "wb") as w:
            w.setnchannels(1); w.setsampwidth(2); w.setframerate(16000)
            w.writeframes(b"\0\0" * 1600)
        shutil.copy(os.path.join(self.d, "x.wav"), self.src)
        self._saved = {k: os.environ.get(k) for k in
                       ("PATH", "NOTCH_WHISPER_MODEL", "S5_TEST_FAKE_LANG",
                        "S5_TEST_FAKE_SUBS", "S5_TEST_FAKE_NOHDR",
                        "S5_TEST_ARGV_FILE")}
        os.environ["PATH"] = self.bin + os.pathsep + (self._saved["PATH"] or "")
        os.environ["NOTCH_WHISPER_MODEL"] = self.model
        os.environ["S5_TEST_ARGV_FILE"] = self.argv_file

    def tearDown(self):
        for k, v in self._saved.items():
            if v is None:
                os.environ.pop(k, None)
            else:
                os.environ[k] = v
        shutil.rmtree(self.d, ignore_errors=True)

    def _run_online(self, lang, subs, nohdr=False):
        os.environ["S5_TEST_FAKE_LANG"] = lang
        os.environ["S5_TEST_FAKE_SUBS"] = subs
        os.environ["S5_TEST_FAKE_NOHDR"] = "1" if nohdr else ""
        return av.online(self.src, {}, _noop)

    def test_video_language_wins_over_alphabetical(self):
        # 中文视频 + 英文/中文自动字幕：旧写法取 en（文件名排序）。
        out = self._run_online("zh", "en,zh")
        self.assertIn("zh subtitle line", out, "视频原语言的中文字幕必须被选中")
        self.assertNotIn("en subtitle line", out)
        # 视频原语言来自同一次 yt-dlp 调用的 --print "%(language)s"。
        argv = open(self.argv_file).read()
        self.assertIn("--print", argv, "必须用 --print 取视频语言")
        self.assertIn("%(language)s", argv)
        # S5 评审第 1 轮必改 1：--print 隐含 --simulate——字幕调用必须
        # 带 --no-simulate，否则真 yt-dlp 不写字幕、全部退到音频转写。
        self.assertIn("--no-simulate", argv,
                      "字幕调用必须带 --no-simulate（--print 隐含 --simulate）")

    def test_video_language_en_overrides_chinese_priority(self):
        # 英文视频 + 中/英字幕：原语言优先于「中→日→英」的通用顺序。
        out = self._run_online("en", "zh,en")
        self.assertIn("en subtitle line", out)
        self.assertNotIn("zh subtitle line", out)

    def test_unknown_video_language_falls_back_to_zh_ja_en(self):
        out = self._run_online("", "en,ja,zh")
        self.assertIn("zh subtitle line", out, "视频语言未知时中文优先")
        out2 = self._run_online("NA", "en,ja")
        self.assertIn("ja subtitle line", out2, "没有中文时日文优先")

    def test_english_only_still_used(self):
        out = self._run_online("fr", "en")
        self.assertIn("en subtitle line", out)

    def test_no_subs_falls_back_to_transcription(self):
        out = self._run_online("zh", "")
        self.assertEqual(out.strip(), "whispered",
                         "没有字幕时照旧走音频转写")

    def test_unparseable_headers_fall_back_to_alphabetical(self):
        # vtt 没有 Language 头 → 无法按语言选 → 旧行为（排序第一个）。
        out = self._run_online("zh", "en,zh", nohdr=True)
        self.assertIn("en subtitle line", out,
                      "头解析不出来时按旧行为取排序第一个")


if __name__ == "__main__":
    unittest.main()