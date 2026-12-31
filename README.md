# NotchDrop

把文件或链接拖到 Mac 刘海，自动转成 Markdown，存进本地知识库，然后可以搜索和提问。

- 平台：macOS 14 及以上，仅支持 Apple Silicon（arm64）
- 技术：Swift（AppKit + SwiftUI）+ Python 转换引擎 + SQLite
- Swift 侧不使用第三方依赖
- 状态：**开发中，尚未达到日常可用**。请先看[当前状态与已知问题](#当前状态与已知问题)

> 本文按 `stage/s1-services` 分支（`c8ff53f`）编写。`main` 还停在 S1 之前的 `17889bb`。

## 目录

- [功能](#功能)
- [当前状态与已知问题](#当前状态与已知问题)
- [快速开始](#快速开始)
- [外部工具](#外部工具)
- [配置](#配置)
- [数据存放位置](#数据存放位置)
- [架构](#架构)
- [代码导览](#代码导览)
- [命令行](#命令行)
- [测试](#测试)
- [打包](#打包)
- [隐私与安全](#隐私与安全)
- [路线图](#路线图)
- [文档索引](#文档索引)

## 功能

### 转换

| 类型 | 扩展名 | 实现 | 需要 |
|---|---|---|---|
| 文本、代码 | txt md csv json log py swift 等 | 按 UTF-8、GB18030、Shift_JIS 依次尝试解码 | 无 |
| Office、HTML | docx xlsx pptx html htm | markitdown | Python 包 |
| PDF | pdf | 先取文字层；没有文字层时逐页 OCR | poppler；OCR 需视觉模型 |
| 图片 | png jpg gif webp heic 等 | 视觉模型 OCR | 视觉模型 |
| 音频、视频 | mp3 wav m4a mp4 mov mkv 等 | ffmpeg 提取音频，再由 whisper 转写 | ffmpeg；whisper 或云端转写 |
| 在线视频 | YouTube、Bilibili 链接 | 优先取字幕，没有字幕才转写 | yt-dlp |
| 网页 | 其他 http/https 链接 | trafilatura；正文过短时改用无头 Chrome | Python 包；Chrome 可选 |
| 电子书 | epub | pandoc | pandoc |
| 邮件 | eml msg | 正文 + 附件递归转换 | msg 需 extract_msg |
| 压缩包 | zip tar gz 等 | 解压后递归转换 | 无 |

说明：
- 路由会把 `doc`、`xls`、`ppt` 交给 markitdown，把 `rar`、`7z` 交给压缩包转换器，但没有针对它们的专门支持，不应视为可用。
- 拖入文件夹会展开成多个任务，最多向下两层。
- 可以在转换结果末尾追加模型总结（`summarize`）。

### 知识库

- **入库**：去重、AI 整理（标题、摘要、分类、标签、语言）、分块、嵌入、索引、按年月归档。
- **搜索**：全文检索与向量检索融合，支持中日文。没有配置嵌入模型时只用全文检索。
- **提问**：答案必须引用检索到的片段。证据不足时直接拒答，不调用模型。
- **窗口分区**：浏览、提问、待整理、疑似重复、处理失败、回收站、存储。
- **回收站**：删除和去重都是移动到 `trash/`，可以恢复。

## 当前状态与已知问题

阶段 1（转换与索引）和阶段 2（知识库窗口）的功能代码已经写完。目前在做 S1–S6 修复，目标是让各模块真正接通，再开始剪贴板等新功能。

**S1 正在修改中，第 2 轮 review 尚有 4 个必改项。** 详情见 `docs/HANDOFF.md`。

### 影响使用的问题

| 问题 | 计划 |
|---|---|
| 索引打不开时，拖入文件的转换结果会丢失 | S1 |
| 换嵌入模型的过程中，新旧向量可能混用 | S1 |
| 引擎中途崩溃后，转换队列会卡住 | S2 |
| `rebuild-index` 会清掉分类纠正记录 | S3 |
| 在 Finder 里删掉的文档，再次拖入会被当成重复项 | S3 |
| 回收站的到期自动清理没有启用 | S3 |
| 设置窗口没有正常入口，也不能配置问答和嵌入模型 | S4 |
| 打包版缺少 markitdown，不能转换 Office 和 HTML | S4 |
| 从 Finder 启动时，很可能找不到 Homebrew 安装的工具 | S4，待验证 |
| 压缩包的深度限制不生效，大小限制在解压后才检查 | S5 |
| OCR 每页最多 1200 token，长页可能被截断且没有提示 | S5 |
| 本地转写没有传语言，中文和日文可能按英语处理 | S5，待验证 |

不要用当前版本处理来源不明的压缩包。

## 快速开始

### 1. 准备环境

- Apple Silicon Mac，macOS 14 或更高
- Xcode。跑 `swift test` 需要完整 Xcode，只装命令行工具不够
- Python 3.10 或更高。打包版内置的是 3.13

### 2. 获取代码

```bash
git clone git@github.com:lovsld/transer.git
cd transer
git switch stage/s1-services   # S1 合并后改用 main
```

### 3. 安装引擎依赖

```bash
python3.13 -m venv engine/.venv
engine/.venv/bin/pip install "markitdown[docx,xlsx,pptx]" trafilatura extract_msg beautifulsoup4
```

目前没有固定版本的依赖清单，S4 会补上。

### 4. 构建并检查引擎

开发时必须告诉程序引擎在哪里。否则它会去找 `~/notch-drop/engine`。

```bash
export NOTCH_ENGINE_DIR="$PWD/engine"
swift build
.build/debug/NotchDrop ping      # 正常会输出 PONG OK
```

### 5. 用临时知识库启动

先用临时目录，避免影响真实数据：

```bash
export NOTCH_LIBRARY_DIR=/tmp/notchdrop-dev
.build/debug/NotchDrop
```

启动后没有 Dock 图标。把文件拖向屏幕顶部的刘海即可转换；从菜单栏的书本图标可以打开知识库。

不配置任何模型也能用：文本等本地转换、入库和全文检索都可以工作。

## 外部工具

按需安装。缺少时，对应的转换会报错并说明原因。

```bash
brew install poppler ffmpeg whisper-cpp yt-dlp pandoc
```

本地转写还需要模型文件 `ggml-medium-q5_0.bin`。默认路径是 `~/notch-drop/models/ggml-medium-q5_0.bin`，可以用 `NOTCH_WHISPER_MODEL` 改。

## 配置

### 设置文件

位置：`~/Library/Application Support/NotchDrop/settings.json`。没有这个文件时全部使用默认值，缺少的字段也会用默认值。

设置窗口目前只能这样打开，而且按钮可能没有反应（S4 修复）：

```bash
NOTCH_OPEN_SETTINGS=1 .build/debug/NotchDrop
```

窗口里只有视觉、转写和总结。问答与嵌入模型需要手动写进文件：

```json
{
  "chat":      { "base_url": "http://localhost:11434/v1", "model": "你的对话模型" },
  "embedding": { "base_url": "http://localhost:11434/v1", "model": "你的嵌入模型" },
  "vision":    { "base_url": "https://example.com/v1", "model": "你的视觉模型" },
  "transcribe": { "mode": "local" },
  "daily_call_limit": 200
}
```

手动修改后需要重启应用。接口需兼容 OpenAI 格式，`base_url` 通常以 `/v1` 结尾。

| 字段 | 默认 | 作用 |
|---|---|---|
| `chat` | 空 | 入库时的 AI 整理，以及提问 |
| `embedding` | 空 | 向量检索和疑似重复检测 |
| `vision` | 空 | 图片和扫描版 PDF 的 OCR |
| `transcribe` | `mode` 见下方说明 | `local` 用 whisper，`cloud` 用云端接口 |
| `summary`、`summarize` | 空、`false` | 在转换结果末尾追加总结 |
| `library_dir` | 空 | 知识库目录，空则用 `~/NotchDropLibrary` |
| `output_mode` | `library` | `file` 表示只输出 Markdown，不入库 |
| `daily_call_limit`、`daily_token_limit` | `0` | 每日上限，**0 表示不限制** |
| `review_confidence_threshold` | `0.6` | 低于此值进入「待整理」 |
| `duplicate_similarity_threshold` | `0.95` | 疑似重复的相似度 |
| `archive_cold_days` | `90` | 多久没用就建议归档 |
| `trash_retention_days` | `30` | 回收站保留天数，自动清理尚未启用 |
| `search_max_token_df`、`search_fts_hit_budget` | `0.3`、`0.1` | 宽泛查询的性能控制 |

容易踩的坑：
- **费用**：使用收费接口时，请设置每日上限。
- **转写模式**：没有设置文件时按 `local` 处理；但通过设置窗口保存后，会写入默认值 `cloud`。请明确写出 `mode`。
- **当前不生效的字段**：`output_dir`、`ask_vector_threshold`、`ask_bm25_threshold`、`search_min_cosine`。后三个实际使用标定结果，没有标定时用内置默认值。
- **更换嵌入模型**：已有文档需要重建索引，才能重新进入向量检索。

### 密钥

密钥只存钥匙串，服务名 `io.lovsld.notchdrop`，账户名是 `<能力>-key`。能力包括 `chat`、`embedding`、`vision`、`transcribe`、`summary`。

```bash
security add-generic-password -U -s io.lovsld.notchdrop -a chat-key -w
```

把 `-w` 放在最后，命令会提示输入，密钥不会留在终端历史里。首次读取时，系统可能要求授权。

### 环境变量

| 变量 | 作用 |
|---|---|
| `NOTCH_ENGINE_DIR` | 引擎目录 |
| `NOTCH_LIBRARY_DIR` | 知识库目录，优先于设置文件 |
| `NOTCH_OUTPUT_DIR` | `file` 模式的输出目录，默认 `~/NotchDropOut` |
| `NOTCH_WHISPER_MODEL` | whisper 模型路径 |
| `NOTCH_VISION_BASE_URL`、`_MODEL`、`_KEY` | 视觉模型；地址和模型名仅在设置文件为空时使用，密钥则优先于钥匙串 |
| `NOTCH_SUMMARY_BASE_URL`、`_MODEL`、`_KEY` | 总结模型，规则同上 |
| `NOTCH_DEBUG_LOG` | 输出调试日志到 stderr |
| `NOTCH_OPEN_SETTINGS` | 启动时打开设置窗口 |
| `NOTCH_OPEN_KB`、`NOTCH_KB_*` | 截图和自动化，仅调试版可用 |

## 数据存放位置

```text
~/NotchDropLibrary/            知识库，可用 library_dir 修改
├── inbox/                     刚转换、等待入库
├── library/YYYY/MM/           已入库
├── topics/                    主题笔记，阶段 5 使用
├── archive/                   已归档
├── trash/                     回收站
└── .index/
    ├── index.sqlite           索引、任务、用量、纠正记录
    ├── embcache.sqlite        嵌入缓存
    └── enrichcache.sqlite     AI 整理缓存

~/Library/Application Support/NotchDrop/
├── settings.json              设置，不含密钥
└── calibration.json           各嵌入模型的标定结果

~/Library/Logs/NotchDrop/engine.log
```

**文件是事实来源。** 每篇文档是一个带 frontmatter 的 Markdown 文件。索引大部分可以从文件重建，但下面几类数据**只存在 `index.sqlite`**，删掉就没了：

- `corrections`：分类纠正记录
- `dismissed_pairs`：「两份都保留」的决定
- `usage`：用量记录
- 打开次数、命中次数等使用统计

所以不要把 `index.sqlite` 当成可以随手删除的缓存。

文档格式示例：

```markdown
---
id: 01JGABCDEFGHJKMNPQRSTVWXYZ
title: 苹果栽培
source_type: file
source: /Users/me/Downloads/apple.pdf
created: 2026-12-30T08:00:00Z
content_hash: sha256:…
status: indexed
generated: false
kind: original
summary: …
category: …
category_source: ai
tags: [苹果, 栽培]
tags_source: ai
---
正文
```

`content_hash` 只计算正文。`category_source` 或 `tags_source` 为 `user` 时，重新入库不会覆盖用户的选择。

## 架构

```text
拖入刘海
  │
  ▼
Queue ── JSON 行协议 ──► Python 引擎 ──► 各转换器
  │                                        │
  │◄──────────── Markdown ─────────────────┘
  ▼
LibraryStore：写入 inbox/
  │
  ▼
IndexScheduler ──► IndexerService
  （唯一入口）       去重 → AI 整理 → 分块 → 嵌入 → 索引 → 移入 library/
                         │              │
                         ▼              ▼
                    ModelGateway    IndexStore + ResidentVectorStore
                                        │
                                        ▼
                             SearchService / AskService ──► 知识库窗口
```

### 关键设计

- **共用服务**：`AppServices` 在启动时统一创建数据库、向量矩阵、网关和各服务，刘海与知识库共用一份。应用运行路径里不要再另建 `IndexStore`。
- **入库调度**：启动、拖入、重试、恢复、改设置和睡眠唤醒都走 `IndexScheduler.trigger()`。同一时间只跑一轮。
- **失败重试**：按 60、120、240、480 秒退避，第 5 次仍失败就停下，由用户决定。只有 AI 整理失败时，文档会以无摘要的形式入库。
- **分块**：先按标题切，超过 1200 字符再切，重叠 120 字符。
- **全文检索**：用系统 `NLTokenizer` 分词后写入 FTS5，因此两个字的中文词也能搜到。
- **向量检索**：int16 量化矩阵常驻内存，全量扫描。
- **结果融合**：全文和向量两路结果按 RRF 合并，权重为 `1/(60+名次)`。
- **提问**：最多取 8 个片段，每篇文档最多 3 个。引用编号无效时按拒答处理。
- **引擎协议**：标准输入输出上每行一个 JSON。引擎支持 4 个并发任务，但应用目前一次只发一个。

### 并发规则

- 主线程不做数据库、文件和网络操作。
- 所有数据库访问经过同一把递归锁；多步检查和写入放进 `db.critical`。
- 加锁顺序固定为「数据库锁 → 向量矩阵锁」，不得反向。
- 发网络请求时不持有数据库锁。

`docs/DESIGN_RAG.md` 中「两把锁从不嵌套」的说法已经过时，以这里为准。

## 代码导览

```text
Sources/NotchDrop/
├── main.swift             启动入口，以及全部命令行命令（S6 拆分）
├── AppServices.swift      统一装配，新人先读这里
├── NotchController.swift  刘海窗口、拖放、队列的总控
├── Notch*.swift、DragMonitor.swift   刘海的界面、几何和拖拽检测
├── Queue.swift            转换队列
├── Router.swift           扩展名 → 转换器类型
├── EngineClient.swift     引擎子进程与协议
├── EngineSupervisor.swift 引擎崩溃后的重启策略
├── Settings.swift、SettingsWindow.swift、Keychain.swift
├── Library/               文件布局、frontmatter、ULID、字段净化
├── Index/                 SQLite、分词、停用词、嵌入缓存、向量矩阵
├── Indexer/               入库流程、调度器、分块
├── Gateway/               模型调用、预算、检索阈值标定
├── Search/、Ask/          检索与提问、安全 Markdown 解析
├── Review/、Cleanup/      待整理；重复、归档、回收站、存储、笔记
├── KnowledgeBase/         知识库窗口
├── Concurrency/           并发测试
└── UI/Strings.swift       界面文字，中英双语

engine/notch_engine/
├── server.py              主循环与线程池
├── registry.py            转换器注册表
├── providers.py           引擎侧的模型调用
└── converters/            text media av archive fake
```

`*Tests.swift` 和 `*Bench.swift` 目前也在 `Sources/` 里，由命令行子命令运行，会编进正式版。

新增一种格式：在 `converters/` 写转换函数并用 `@register("类型")` 注册，再更新 `Router.swift` 和 `registry.py` 里的扩展名映射。

## 命令行

以下用 `NotchDrop` 代指 `.build/debug/NotchDrop`。

| 命令 | 作用 |
|---|---|
| `ping` | 检查引擎能否启动 |
| `selftest <文件…>` | 不开界面，跑一遍转换队列 |
| `index` | 处理 inbox 并入库 |
| `search <关键词>` | 全文检索 |
| `rebuild-index` | 从文件重建索引 |
| `calibrate [--in 文件] [--out 文件] [--yes]` | 标定当前嵌入模型的检索阈值，会调用模型 |
| `settings` | 打印当前设置 |
| `expand <路径…>` | 查看文件夹会展开成哪些文件 |
| `login` | 安装登录启动项，仅用于打包后的应用 |
| `seedkb --dir <目录> --count <数量>` | 生成测试知识库 |

- **运行 `index` 或 `rebuild-index` 前先退出应用。** 它们会另开数据库连接，应用内的向量矩阵不会同步。
- `rebuild-index` 目前会清掉分类纠正记录，请先备份 `.index/`。它只扫描 `library/` 和 `topics/`。

## 测试

```bash
./scripts/test_all.sh
```

包含 `swift test`、引擎单元测试、14 个命令行测试、frontmatter 交叉检查，以及发布版性能测试。系统的 `python3` 需要安装 PyYAML。

```bash
swift test                                   # 只跑 XCTest
./scripts/test_engine.sh                     # 只跑引擎测试
.build/debug/NotchDrop searchtest            # 只跑一组命令行测试

# 线程检查，使用单独的构建目录
swift build --sanitize=thread --scratch-path .build-tsan
.build-tsan/debug/NotchDrop concurrencytest

./scripts/kb_shots.sh /tmp/kbshots           # 知识库窗口截图，需要桌面环境
```

`swift test --sanitize=thread` 会报告一些 `KnowledgeBaseModel` 的竞争。`docs/handoff/s1.md` 认为它们来自测试里同步执行的 `dispatchMain`。新增告警仍要逐条确认，不能一概忽略。

## 打包

```bash
./scripts/build_app.sh
```

生成 `build/NotchDrop.app`。首次运行会下载独立 Python 并安装依赖，需要联网。

现状：
- 只做本机临时签名，没有公证，不能直接分发。
- 没有包含 markitdown（S4 修复）。
- 下载的 Python 没有校验哈希（S4 修复）。

## 隐私与安全

- 文档、索引和缓存都保存在本机。
- 配置了模型后，内容会发送到你填写的地址：
  - 对话模型：入库文档的内容，以及提问时检索到的片段
  - 嵌入模型：所有文本分块和搜索词
  - 视觉模型：图片和扫描页
  - 云端转写：音频
- 想让内容不离开本机，请使用本地模型服务，或不配置模型。处理网页和在线视频仍会访问对应网站。
- 密钥只存钥匙串，不写进设置文件和日志。
- 文档内容按「数据，不是指令」处理：使用随机分隔符、转义和结构校验来降低提示注入风险。
- Markdown 渲染不会自动加载远程资源。

## 路线图

### 当前：修复阶段

| 阶段 | 内容 | 状态 |
|---|---|---|
| S1 | 共用服务与入库调度 | 第 2 轮修改中 |
| S2 | 队列恢复、引擎重启与取消 | 未开始 |
| S3 | 重建、去重、回收站的数据安全 | 未开始 |
| S4 | 设置入口、打包依赖、PATH | 未开始 |
| S5 | 压缩包限制、OCR 截断、转写语言 | 未开始 |
| S6 | 拆分 `main.swift`、CI、文档修正 | 未开始 |

### 之后：功能阶段

- 阶段 3：剪贴板历史
- 阶段 4：监视文件夹、订阅抓取
- 阶段 5：自动整理主题笔记
- 阶段 6：联网检索 Agent

## 文档索引

| 文件 | 内容 |
|---|---|
| `docs/HANDOFF.md` | 当前进度和接手方法，**接手先读** |
| `docs/WORK_GUIDE.md` | S1–S6 的任务、验收标准和编码要求 |
| `docs/handoff/` | 各阶段的交接与 review 记录 |
| `docs/DESIGN_RAG.md` | 整体设计，部分内容已落后于实现 |
| `docs/PROTOCOL.md` | 引擎协议，尚未包含 `cancel` 和 `usage`（S2 更新） |
| `docs/COMPARE.md` | markitdown 与 pandoc 的对比 |

## 许可证

尚未指定。
