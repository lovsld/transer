# S5 评审意见（第 1 轮）

- 审查对象：`stage/s5-converters` @ `bef45d3`（基线 origin/main 6e16a54）
- 结论：**暂不通过。** 三项如下。

## 必改（按顺序）

### 1. `--print` 隐含 `--simulate`，字幕不再写出
位置：`engine/notch_engine/converters/av.py` 的 online()。
给 yt-dlp 加 `--print`（第 7 项取视频语言）后它隐含 `--simulate`——`--write-subs` 被跳过，所有在线视频都退到下载音频转写。
本机 yt-dlp 2026.12.12 离线实测确认（`--load-info-json` 加内联字幕 data）：现写法写出 0 个 vtt，加 `--no-simulate` 后写出 zh 和 en。
要求：修（加 `--no-simulate` 或等效）；修后用真 yt-dlp 按这个离线办法验一次；假 yt-dlp 的测试要模拟这个行为（带 `--print` 而没有 `--no-simulate` 就不写字幕）。

### 2. 文件数上限只在解压完后的 _recurse 里计
位置：`archive.py`。
零字节或极小条目的压缩包会先全部落盘（不耗字节额度），每个条目还各输出一行跳过说明。
要求：解压时计数、超限立即停；跳过说明合并或限量。zip 和 tar 都测，用几千个条目即可。

## 应改

### 3. 每日上限不计云端转写
云端转写用量已记为 `transcribe`，但 `ModelGateway.budgetExceeded` 的能力列表没有它，每日上限不计转写。

## 交回时

本文存为 `docs/handoff/s5-review-1.md`，在 `s5.md` 追加回应。追加提交，推送后停下。