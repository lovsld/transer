#!/bin/bash
# Step 2e/2f deliverable: REAL window screenshots of the knowledge-base
# window. Each case launches the DEBUG build with the automation hooks
# (NOTCH_OPEN_KB / NOTCH_KB_POS / NOTCH_KB_QUERY / NOTCH_KB_SELECT /
# NOTCH_KB_SECTION / NOTCH_KB_ASK*), waits for the window id the app
# publishes, captures THAT NSWindow with `screencapture -l` (rect captures
# fail in this session; per-window ids work), then kills the app.
#
#   scripts/kb_shots.sh [outdir]     default /tmp/kbshots
#
# Run it from a terminal session WITH a desktop (the window-server capture
# path needs one); headless sessions automatically fall back to the app's
# offscreen ImageRenderer capture of the same view hierarchy.
#
# Shot → acceptance item map (PHASE2_TASK.md / spec §3):
#   browse      2e 主窗口三栏:侧边栏计数 / 文档浏览列表 / 详情占位
#   query-zh    2e 中文 FTS 搜索(苹果)+ 选中首条结果 → 详情渲染
#   query-ja    2e 日文查询(京都)—— CJK 分词搜索路径
#   rich        2f 富文本文档详情:SafeMarkdown 标题/加粗/链接/代码块
#   ask         2f 提问分区:stub 回答 + 引用芯片(citation chips)
#   refuse      2f 无证据拒答提示(量子纠缠——库外问题,0 次 chat 调用)
#   review      2f 待整理分区:review 队列列表
#   duplicates  2f 疑似重复分区(§2 后走均值缓存;种子库无向量 → 空态)
#   storage     2f 存储分区:容量统计 + 标定入口状态行
set -u
cd "$(dirname "$0")/.."
BIN=.build/debug/NotchDrop
LIB=/tmp/notchdrop-kbshots-lib
OUT=${1:-/tmp/kbshots}

# The automation hooks are DEBUG-only (a release binary must not contain
# them — test_all.sh asserts that), so the screenshots need a debug build.
echo "== swift build (debug — hooks are DEBUG-only)"
swift build >/dev/null 2>&1 || { echo "build failed"; exit 1; }
[ -x "$BIN" ] || { echo "missing $BIN"; exit 1; }

mkdir -p "$OUT"
rm -rf "$LIB"
"$BIN" kbshotseed --dir "$LIB" >/dev/null

shot() { # shot <name> [KEY=VAL ...]
  local name="$1"; shift
  # 1) real window capture: publish the CGWindowID, screencapture -l it.
  rm -f /tmp/kb_window_id.txt
  env NOTCH_LIBRARY_DIR="$LIB" NOTCH_OPEN_KB=1 NOTCH_KB_POS=1 "$@" "$BIN" >/dev/null 2>&1 &
  local pid=$!
  local i=0
  while [ ! -f /tmp/kb_window_id.txt ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i+1)); done
  local wid
  wid=$(cat /tmp/kb_window_id.txt 2>/dev/null)
  sleep 1.5                       # let the view render + async loads land
  if [ -n "$wid" ] && screencapture -l "$wid" -o "$OUT/$name.png" 2>/dev/null \
     && [ -s "$OUT/$name.png" ]; then
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    echo "shot: $OUT/$name.png (real window $wid)"
    return
  fi
  # 2) no display in this session (screencapture returns black/fails):
  #    fall back to the app's offscreen ImageRenderer capture of the same
  #    view hierarchy (renderSafe containers).
  kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  env NOTCH_LIBRARY_DIR="$LIB" NOTCH_OPEN_KB=1 NOTCH_KB_SHOT="$OUT/$name.png" "$@" "$BIN" >/dev/null 2>&1
  echo "shot: $OUT/$name.png (ImageRenderer fallback — no display in session)"
}

shot browse
shot query-zh   NOTCH_KB_QUERY=苹果   NOTCH_KB_SELECT=1
shot query-ja   NOTCH_KB_QUERY=京都
shot rich       NOTCH_KB_QUERY=远程 NOTCH_KB_SELECT=1
shot ask        NOTCH_KB_SECTION=ask NOTCH_KB_ASK=1 NOTCH_KB_ASK_STUB=1 \
                NOTCH_KB_QUESTION=苹果怎么修剪
shot refuse     NOTCH_KB_SECTION=ask NOTCH_KB_ASK=1 NOTCH_KB_ASK_STUB=1 \
                NOTCH_KB_QUESTION=量子纠缠
shot review     NOTCH_KB_SECTION=review
shot duplicates NOTCH_KB_SECTION=duplicates
shot storage    NOTCH_KB_SECTION=storage
echo "done: $OUT"