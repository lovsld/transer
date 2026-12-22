# 设计文档:Mac 本地 RAG 知识库(对应需求文档 V3)

状态:**待确认**。本文回答需求文档全部开放问题(§12),并给出模块划分、数据模型、
引擎协议扩展与选型理由。确认前不写代码。

---

## 1. 现状核对(需求文档 §2)

逐条核对结果——**全部属实**,另有四点补充发现:

| 需求文档说法 | 实际 | 结论 |
|---|---|---|
| JSON-lines stdio 协议,`ping`/`convert` → `pong`/`result`/`progress`/`error`,串行 | `docs/PROTOCOL.md` + `server.py` 一致 | ✅ |
| 转换器注册表 11 类 | `registry.py` + `converters/`:text/office/pdf/image/audio/video/url/archive/epub/mail/online,另有 fake(测试) | ✅ |
| providers.py OpenAI 兼容;settings.json 三能力 local/cloud;key 在 Keychain | `providers.py`、`Settings.swift` 一致(Keychain service `io.lovsld.notchdrop`) | ✅ |
| Output 写 `~/NotchDropOut/<name>.md` | `Output.swift` 一致(可用 `NOTCH_OUTPUT_DIR` 覆盖) | ✅ |
| 遗留:Tailscale 默认主机名 ×2、写死 key `"1993"` ×2 | `providers.py:66,74` 与 `:58,67` | ✅ 待清理 |
| 遗留:PDF 固定 `/tmp/notchdrop_pdf_page*` | `media.py:54` | ✅ 待清理 |
| 遗留:日志不含 key 与正文 | PROTOCOL.md 规则,现状遵守 | ✅ |

**补充发现(影响设计)**:

1. **工具链无 SwiftUIMacros 插件**(CLT-only,Swift 6.4.2 / macOS 27.2 SDK):
   `@State`/`@Environment`/SwiftData 的 `@Model` 宏都编译不过;`@Observable`/`@Bindable`
   可用。主窗口 UI 与剪贴板存储选型都受此约束(已在刘海重写中验证)。
2. **打包不含 venv**:`build_app.sh` 把 `engine/` 拷进 bundle 时删掉 `.venv`;引擎运行时
   依赖 `NOTCH_ENGINE_DIR` 指向的现成 venv(当前开发机在仓库 `engine/`,43MB,Python 3.15)。
   分发形态需要在阶段 1 定夺(见 §12.7)。
3. **系统 SQLite 3.54 自带 FTS5** ✅(Swift `import SQLite3` 即用);**无 sqlite-vec**,
   向量检索需要选型(见 §5.2)。
4. **重外部依赖已是可选**:`ffmpeg`/`whisper-cli`/`yt-dlp`/`pdftoppm` 全部走
   `shutil.which`,缺失时报可读错误;`archive.py` 已有深度/总量防护(MAX_DEPTH=3、
   MAX_TOTAL=200MB),但 zip 条目**路径穿越**防护未做。

---

## 2. 总体架构与模块划分

```
┌─ Swift App ─────────────────────────────────────────────────────────────┐
│                                                                          │
│  UI 层        刘海(现有,收集/状态)  主窗口(知识库)  剪贴板面板  设置      │
│                    │                 │               │          │        │
│  应用服务     SourceHub ──────────► LibraryStore   ClipboardMgr Settings  │
│               (来源适配器注册/调度)      (文件+frontmatter)  (采集/历史)    │
│                    │                    │                                 │
│                    ▼                    ▼                                 │
│               Indexer ◄─────────── IndexStore                             │
│            (管道: 规范化→去重→       (SQLite: documents/chunks/          │
│             增强→分块嵌入→索引)        tags/categories/links/jobs/        │
│                    │                  corrections/usage + FTS5)           │
│                    ▼                                                     │
│               ModelGateway ── HTTP ──► 用户端点(chat/embedding/…)        │
│               (ModelProvider 协议、                                      
│                预算、用量、预设)                                          │
│                    │                                                     │
│                    ▼ stdio JSON-lines(并发扩展,见 §4)                   │
│  Python 引擎    server(线程池) → converters(现有) + fetch + agent 循环   │
└──────────────────────────────────────────────────────────────────────────┘
```

### Swift 侧新模块(`Sources/NotchDrop/` 按目录扩展)

| 模块 | 职责 | 阶段 |
|---|---|---|
| `Library/LibraryStore` | 目录布局、frontmatter 读写(自写 YAML 子集解析)、ULID、content_hash、inbox→library 移动、trash | 1 |
| `Library/ULID` | 26 字符 Crockford base32,~30 行,无依赖 | 1 |
| `Index/IndexStore` | SQLite 封装(`import SQLite3`,系统库):8 张表 + FTS5 + 向量 BLOB;整体可删可重建 | 1 |
| `Index/VectorStore` | 向量存取与相似度检索的**协议**;v1 实现 = BLOB + int8 量化暴力扫描(§5.2) | 1 |
| `Gateway/ModelGateway` | `ModelProvider` 协议;vision/transcribe/chat/embedding/search 五能力;用量统计、预算、429 退避、预设与"测试连接" | 1 |
| `Indexer/IndexerService` | 后台低优先级队列;管道五步;`jobs` 表持久化、幂等恢复、退避重试;FSEvents 防抖 + 启动全量补扫 | 1 |
| `Sources/SourceAdapter` | 协议:`declare()`(类型/触发/权限/成本)+ `collect() -> [IngestItem]`。实现:DragSource(包装现有 Queue/Router/DropExpander)、ManualNote | 1–2 |
| `Indexer/Consolidator` | 聚类 → 主题笔记草稿(`generated: true`,逐条带引用) | 5 |
| `Clipboard/ClipboardManager` | 0.5s 轮询、隐私标记、排除列表、历史 SQLite、防自循环 | 3 |
| `UI/MainWindow` | 浏览/搜索/提问/待整理/重复/失败/来源管理/存储面板(纯 SwiftUI + `@Observable`,无宏) | 2 |
| `UI/ClipboardPanel` | 热键面板(Carbon `RegisterEventHotKey`,⌥⌘V) | 3 |
| `Sources/FolderWatchSource` 等 | FSEvents 文件夹、订阅、Agent | 4/6 |

### Python 引擎侧

| 模块 | 职责 | 阶段 |
|---|---|---|
| `server.py` 改造 | 主循环读行 → 任务派发到**线程池**;stdout 写锁;`cancel`/`fragment`/`log` 事件;健康监测 | 1(基础)/4(并发全量) |
| `converters/`(现有) | 原样复用;修遗留三项 | 1 |
| `fetch.py` | URL/RSS 抓取 + 正文提取(trafilatura),产出 fragment | 4 |
| `agent.py` | Agent 循环:检索→抓取→提取→fragment;预算/robots/UA/最小权限/提示注入防护 | 6 |
| `providers.py` | 删遗留;保留给**转换器内部**(vision OCR、transcribe、convert 时 summarize)与 agent 用 | 1 |

---

## 3. 数据模型

### 3.1 文档(磁盘,事实来源)

按需求 §4.2 的 frontmatter,补充两点实现约定:

- **解析器**:自写 YAML 子集解析(平铺 key、标量、字符串数组),不引依赖;
  解析失败 → 文档进"处理失败",不丢。
- **写入规则**:AI 只写 frontmatter 的 `summary/tags/category/language/…` 字段与
  `topics/` 新文件;**正文永不被 AI 改写**(阶段 5 有自动化测试断言原文哈希不变)。
- `derived_from`/`links`:主题笔记 ↔ 原文的双向跳转由索引 `links` 表提供,
  frontmatter 里 `derived_from` 是冗余追溯(文件被单独拷走也能看懂)。

### 3.2 索引(`.index/index.sqlite`,可重建缓存)

```sql
documents(id TEXT PK, path TEXT, title TEXT, source_type TEXT, source TEXT,
          created INT, content_hash TEXT, language TEXT, category TEXT,
          status TEXT, generated INT, kind TEXT, enriched_by TEXT,
          embedding_model TEXT, indexed_at INT)
chunks(id INTEGER PK, doc_id TEXT, ordinal INT, text TEXT,
       vector BLOB, dim INT)                -- FTS5 虚表 chunks_fts 同步
tags(id PK, doc_id, tag)                    -- categories 同理
links(src TEXT, dst TEXT, kind TEXT)        -- derived_from / 引用
jobs(id PK, doc_id, stage TEXT, state TEXT, attempts INT,
     next_at INT, payload TEXT)             -- 持久化队列,幂等恢复
corrections(id PK, doc_id, field TEXT, old TEXT, new TEXT, at INT)
usage(day TEXT, capability TEXT, calls INT, tokens INT)
```

- **重建一致性测试**:随机建 N 篇 → 索引 → 删 `.index/` → 仅凭文件重建 →
  断言文档集合、FTS 结果、向量距离排序一致(阶段 1 验收)。
- **iCloud 用法**:`.index/` 以点开头目录存放;实测 iCloud Drive 会同步点目录,
  因此提供设置项"索引放 Library 外"(默认 Library 内,出问题可一键挪走);
  两种放法都以重建测试覆盖。
- **不同嵌入模型不混索引**:`embedding_model` 写进每篇 frontmatter 与 documents 表;
  设置里检测到不一致 → 提示"重建索引"。

### 3.3 剪贴板历史(独立 SQLite:`.index/clipboard.sqlite`)

条目:`id, kind(text/rich/image/file/url), text, types, file_ref, bytes, pinned,
created, origin(采集/转换结果)`。大对象(图片)落盘 `.index/clipboard-blobs/`。
独立文件而非并入索引库:清空历史、隐私排除都不该碰知识库索引。

---

## 4. 引擎协议扩展

现协议已有 `id`;扩展为**多任务在途**:

```
Swift → engine:  ping | convert | fetch | agent_run | cancel      (都带 id)
engine → Swift:  pong | result | progress | fragment | log | error | cancelled
```

- **并发模型**:引擎主循环只读行、派发;每个任务一个线程(converters 是阻塞的
  subprocess/HTTP 调用,线程池比 asyncio 贴合);stdout 全局写锁保证行完整。
  在途上限可配(默认 4,convert 重任务另算)。
- **cancel**:worker 在步骤间隙检查取消标志(OCR 逐页、agent 每步之间),
  尽力取消,回答 `cancelled`;Swift 侧 `jobs` 同步标记。
- **fragment/log**:agent 与批量任务的流式事件,按 `id` 归路由;UI 显示进度。
- **健康监测**:Swift 每 30s `ping`;连续 2 次超时或进程退出 → 重启引擎、
  在途任务凭 `jobs` 表重放(幂等:enrich 结果按 `content_hash+model` 缓存,
  重放不重复调模型)。
- **兼容**:旧 `convert` 语义不变;`NOTCH_DEBUG_*` 钩子保留。

### enrich / embed / ask 放哪一侧?(需求 §10 的开放问题)

**结论:放 Swift 侧 ModelGateway;引擎只留转换器内部与 agent 的模型调用。**

理由:
1. Indexer 是 Swift 后台服务,富文本/分块数据本就在 Swift 手里;放引擎侧要把
   大文本再过一遍 stdio 序列化,徒增拷贝;
2. **预算与用量统计**只记一处(Gateway 与设置页同侧),不用跨进程对账;
3. 供应商配置(settings.json + Keychain)Swift 已有一套;引擎侧 providers.py
   保留是因为 OCR/转写/summarize 发生在转换器内部、以及 agent 循环在 Python——
   两边读**同一份** settings.json 与 Keychain service,不存在配置分裂;
4. `ask`(带引用问答)是纯"检索 + 一次 chat",检索在 Swift 索引里,放 Swift 最短路径。

代价:providers 逻辑两侧各一份(Python 版已存在,不新增重复,只清理)。

---

## 5. 技术选型与理由

### 5.1 SQLite 访问:裸 `import SQLite3`(否掉 GRDB 与 SwiftData)

- 仓库传统是零第三方依赖;系统 SQLite 3.54 自带 FTS5,够用;
- **SwiftData 被工具链判死**:`@Model` 宏需要 SwiftUIMacros 插件(本机没有,
  刘海重写时已验证);
- GRDB 可用但引入 SPM 依赖与版本面;裸封装一个 `DB.swift`(prepare/bind/row 映射,
  ~200 行)可控。**若阶段 1 发现裸封装太痛,升级 GRDB 是局部替换**(接口隔离在
  IndexStore 后面)。

### 5.2 向量检索:BLOB + int8 量化暴力扫描(否掉首发 sqlite-vec)

- sqlite-vec 是 loadable extension,要随包带 dylib、处理加载失败路径,项目还年轻;
- 目标规模(§13):数万文档 → 估算 ≤10 万 chunk;int8 量化后 768 维 ≈ 0.75KB/chunk,
  10 万 chunk 全量余弦 ≈ 75MB 顺序读 + SIMD 点积,**目标 <200ms**,可接受;
- 接口隔离在 `VectorStore` 协议后:先暴力扫描 + bench 命令实测,超标再换
  sqlite-vec 或 HNSW,**不动上层**;
- 量化只在存储层;相似度计算反量化回 f32,召回排序与 f32 差异实测 <1%。

### 5.3 其他

- **ULID**:自写(Crockford base32,48bit 毫秒 + 80bit 随机),排序即时间序;
- **热键**:Carbon `RegisterEventHotKey`(需求已定,不需辅助功能权限);
- **FSEvents**:Swift `DispatchSource`/FSEvents API,防抖 2s,忽略应用自身写入
  (按 path+mtime 白名单);
- **前台 QoS**:Indexer/Consolidator 用 `.utility` QoS 后台队列,不卡 UI;
- **注入防护**:chat 调用统一走 `Gateway.chatStructured(system:, data:, schema:)` —
  系统提示声明"数据非指令" + 内容用定界标记包裹 + 输出 JSON schema 校验,
  校验失败重试一次再降级;agent 与 indexer 共用。

---

## 6. §12 逐条回答

**1. 商业化与授权** — 建议**官网直发优先**(Developer ID + 公证 + DMG,
Paddle/LemonSqueezy 发许可证 key)。理由:沙盒对本案伤害大——子进程 Python 引擎、
监视任意文件夹、(未来)LaunchAgent 迁移都要脱沙盒或逐个授权;MAS 版可后补。
授权校验收在 `LicenseVerifying` 协议后(离线验签 + 宽限期),**首版不收费、不显示任何购买 UI**。

**2. 模型接入默认体验** — 建议**首启引导 + 供应商预设**(Ollama / LM Studio /
OpenAI 兼容云 / 自定义),预设只是 base_url+model 的模板,配"测试连接"按钮。
不引导也能用(全空 = 纯 FTS5 模式,刘海照常收集)。"官方托管模型服务"的扩展点
= `ModelProvider` 协议本身,不需要额外抽象。

**3. 嵌入模型** — 默认推荐**本地 OpenAI 兼容服务**(Ollama `nomic-embed-text`
之类,零成本、隐私好);云端 API 作为可选项。`NLEmbedding` 系统兜底:
**做实测再定**——512 维、多语言效果一般,若与本地服务差距大则只作为
"什么都没配"时的最后兜底并在 UI 标注效果有限。向量与模型绑定 + 重建流程见 §3.2。

**4. Agent 联网检索** — `SearchProvider` 协议,首发两个实现:**SearXNG**(自建,
免费,推荐)与一个云 API(建议 Tavily,JSON 简单)。**首发只做订阅监测**
(风险/成本可控),主题调研同阶段实现但默认隐藏(flag 打开),验收再放开。

**5. 分类体系** — 按文档默认:**AI 生成 + 纠正演进**。categories 表 + corrections
驱动增强 prompt 的示例;不先做"空间/项目"——分类过滤器 + 标签能覆盖绝大多数
组织需求,等真实用量出现再考虑(类别是虚拟文件夹,加一层不伤文件布局)。

**6. 原始文件副本** — 按文档默认**不保留**;每个来源一个开关"保留原件副本",
存储面板显示原件占用;超限提醒。

**7. 引擎体积与分发** — 现状:venv 43MB(markitdown/oletools/bs4 等占大头),
bundle 目前**不含 venv**(靠 `NOTCH_ENGINE_DIR` 指向现成 venv,分发即断)。
建议:阶段 1 定分发形态 = **首启自建 venv**(`uv` 优先、pip 兜底,脚本进仓库),
预装最小集(text/media)+ 可选组(office=markitdown、url=trafilatura、
mail=extract_msg);whisper 模型(~1.5GB)与 ffmpeg/poppler/yt-dlp 维持
"按需安装 + 可读报错"。给出前后对比数字纳入阶段 1 验收。

**8. 界面语言** — 首发**中文 + 英文**;所有字符串从阶段 1 起进集中目录
(`Strings.swift` 的 enum + 表),不零散内嵌;日文后排。

---

## 7. 测试与性能目标

| 类别 | 用例 | 阶段 |
|---|---|---|
| 索引重建一致性 | 建 N 篇 → 索引 → 删库重建 → 文档集合/FTS/向量排序一致 | 1 |
| 幂等恢复 | 中途杀引擎 → 重启 → jobs 续跑,enrich 不重复调用(按 hash+model 缓存) | 1 |
| 分类纠正采纳 | 纠正 c1 → 相似文档分类跟随(可复现例) | 2 |
| 原文不可改写 | 任意管道跑完,原文 content_hash 不变(含主题笔记生成) | 5 |
| 提示注入对抗 | 含恶意指令的网页/文档:不改行为、不污染摘要/分类/问答、无额外外发请求 | 6(1 起搭框架) |
| 剪贴板 | 隐私标记不记录;自写不重采;清空后库与 blob 都清 | 3 |
| 转换器 | 现有样本测试保留;新增 fetch/agent 样本 | 各阶段 |
| 性能 bench | `NotchDrop bench`:1 万文档/10 万 chunk,FTS 查询 <100ms、向量扫描 <200ms、冷启动索引吞吐记录 | 1 立基准 |

CLI 扩展(与现有 ping/selftest 并列):`index`(手动整理)、`rebuild-index`、
`bench`、`search <query>`——无 UI 也能验收。

## 8. 需法务确认(不自行下结论)

- 隐私政策:数据处理方 = 用户配置的供应商(非我方服务器),是否仍需托管方隐私政策页;
- 日本 个人信息保護法(APPI)下,本地存储 + BYOK 模式的责任边界;
- Paddle/LemonSqueezy 作为收款/许可方的披露要求;
- 引擎抓取的网页内容入库,版权标注建议(fragment 已带 source_url + fetched_at)。

## 9. 阶段映射(执行 §11)

- **阶段 0**:刘海重写(已完成,独立提交,不混入)。
- **阶段 1**:遗留清理(§1 三项)+ LibraryStore/ULID/IndexStore/VectorStore/
  ModelGateway(能力扩展 chat/embedding、预算、测试连接)/Indexer 管道/
  DragSource 改写入 inbox + 保留"仅保存 .md"/协议并发基础/引擎分发定案。
- **阶段 2**:主窗口、混合检索(FTS5+向量融合)、带引用提问、手动笔记、
  待整理/纠正、存储面板、trash。
- **阶段 3**:剪贴板(可与 2 并行)。
- **阶段 4**:监视文件夹、订阅、fetch、调度补跑、协议 cancel/fragment 全量。
- **阶段 5**:Consolidator(聚类、主题笔记草稿、双向引用)。
- **阶段 6**:Agent 循环、SearchProvider、预算合规、对抗测试收口。

每阶段:变更说明 + 运行/测试方法 + 已知限制 + 下阶段前置,随提交说明给出。