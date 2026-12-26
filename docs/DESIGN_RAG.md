# 设计文档:Mac 本地 RAG 知识库(对应需求文档 V3)

状态:**v2,待最终确认**。v1 的八条反馈与三条小问题已全部落入(§10 有逐条对照)。
确认前不写代码。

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

1. **Xcode 已安装但 license 未签**(2026-12-22):签出后 `@State`/SwiftData 宏
   (macOS 平台有 `libSwiftUIMacros.dylib`/`libSwiftDataMacros.dylib`)大概率解禁,
   §5.1 的选型在开工前用一次真实编译复核;**复核不过则维持 v1 结论,不返工设计**。
   刘海重写期间验证过的 `@Observable`/`@Bindable` 路线在两种情况下都成立。
2. **打包不含 venv**:`build_app.sh` 把 `engine/` 拷进 bundle 时删掉 `.venv`;引擎运行时
   依赖 `NOTCH_ENGINE_DIR` 指向的现成 venv(当前开发机在仓库 `engine/`,43MB,Python 3.15)。
   分发方案见 §12.7(**v2 改为随包分发**)。
3. **系统 SQLite 3.54 自带 FTS5** ✅(Swift `import SQLite3` 即用);**无 sqlite-vec**,
   向量检索需要选型(见 §5.2)。
4. **重外部依赖已是可选**:`ffmpeg`/`whisper-cli`/`yt-dlp`/`pdftoppm` 全部走
   `shutil.which`,缺失时报可读错误;`archive.py` 已有深度/总量防护(MAX_DEPTH=3、
   MAX_TOTAL=200MB),但 zip 条目**路径穿越**防护未做(排进阶段 1,见 §9)。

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
│               (ModelProvider 协议、预算、用量记账——                        │
│                含引擎上报的转换器用量)                                     │
│                    │                                                     │
│                    ▼ stdio JSON-lines(并发 + usage 上报 + cancel)        │
│  Python 引擎    server(线程池) → converters(现有) + fetch 工具            │
│                 (agent 编排在 Swift 侧,引擎只当工具人)                    │
└──────────────────────────────────────────────────────────────────────────┘
```

### Swift 侧新模块(`Sources/NotchDrop/` 按目录扩展)

| 模块 | 职责 | 阶段 |
|---|---|---|
| `Library/LibraryStore` | 目录布局、frontmatter 读写(**往返保全**,见 §3.1)、ULID、content_hash(只算正文)、inbox→library 移动、trash | 1 |
| `Library/ULID` | 26 字符 Crockford base32,~30 行,无依赖 | 1 |
| `Index/IndexStore` | SQLite 封装(`import SQLite3`,系统库):8 张表 + FTS5(**CJK 预处理分词**,见 §5.3)+ 向量;整体可删可重建 | 1 |
| `Index/EmbeddingCache` | **独立于索引的嵌入缓存文件**(chunk 文本哈希 + 模型 id → 向量),重建时优先复用 | 1 |
| `Index/VectorStore` | 向量存取与相似度检索的**协议**;实现 = 常驻内存量化矩阵(见 §5.2) | 1 |
| `Gateway/ModelGateway` | `ModelProvider` 协议;五能力;`chatStructured` 注入防护统一入口;**用量/预算唯一记账处**(含引擎经 `usage` 事件上报的转换器用量);预设与"测试连接" | 1 |
| `Indexer/IndexerService` | 后台低优先级队列;管道五步;`jobs` 表持久化(**覆盖 convert 阶段**,拖入任务崩溃不丢)、幂等恢复、退避重试;FSEvents 防抖 + 启动全量补扫 | 1 |
| `Agent/AgentOrchestrator` | **Agent 循环编排(检索→决定→抓取→提取)在 Swift**;抓取/提取调引擎 `fetch` 工具;模型调用走 Gateway;步骤检查点入 `jobs` | 6 |
| `Indexer/Consolidator` | 聚类 → 主题笔记草稿(`generated: true`,逐条带引用) | 5 |
| `Clipboard/ClipboardManager` | 0.5s 轮询、隐私标记、排除列表、历史 SQLite、防自循环 | 3 |
| `UI/MainWindow` | 浏览/搜索/提问/待整理/重复/失败/来源管理/存储面板;Markdown 渲染**不自动加载远程资源**(§6.9) | 2 |
| `UI/ClipboardPanel` | 热键面板(Carbon `RegisterEventHotKey`,⌥⌘V) | 3 |
| `Sources/FolderWatchSource` 等 | FSEvents 文件夹、订阅 | 4 |

### Python 引擎侧

| 模块 | 职责 | 阶段 |
|---|---|---|
| `server.py` 改造 | 主循环读行 → 线程池派发;stdout 写锁;**`usage` 事件上报模型用量**(转换器内 OCR/转写/summarize 的调用与 token 估算)、cancel 检查点、健康监测 | 1 |
| `converters/`(现有) | 原样复用;修遗留三项 + zip 路径穿越 | 1 |
| `fetch.py` | URL/RSS 抓取 + 正文提取(trafilatura),产出 fragment;agent 的**只读工具** | 4 |
| `providers.py` | 删遗留;保留给转换器内部(vision OCR、transcribe、convert 时 summarize)。**agent 不再依赖它**(编排在 Swift) | 1 |

**Agent 编排位置的调整(v2,反馈 §10.3)**:需求文档 §8 原写"在 Python 引擎里运行
Agent 循环";v2 改为 **Swift 编排**——预算/用量/注入防护/取消都集中在 Gateway 一侧,
Python 只保留无状态的抓取与提取工具(`fetch`),`agent_run` 不再是引擎请求类型。
代价:引擎失去独立跑 agent 的能力(CLI 测试要走 Swift);收益:第 6 节全部约束
(预算、最小权限、注入防护、可取消)只实现一次。

---

## 3. 数据模型

### 3.1 文档(磁盘,事实来源)

按需求 §4.2 的 frontmatter,实现约定(v2 按反馈 §10.4 收紧):

- **解析器**:自写 YAML 子集解析,**未知字段原样保留**(解析为不透明节点,
  回写时逐字输出);多行值(块标量 `|`/`>`)支持;解析失败 → 文档进"处理失败",不丢。
- **往返测试**:随机 frontmatter(含未知字段、多行值、中英文冒号)→ 读 → 写 →
  再读,断言字段集合与值逐字相等;
- **正文按字节不变**:AI 只写 frontmatter 的 `summary/tags/category/language/…`
  与 `topics/` 新文件;正文永不被 AI 改写(阶段 5 自动化测试断言);
- **content_hash 只算正文**(不含 frontmatter)——AI 更新摘要不再触发重嵌入;
- **写入规则**:原子替换(写临时文件 + rename);写前校验 mtime 或哈希,
  不一致(用户在外面改过)则重读合并,不盲写;
- **自写入识别**:不用 path+mtime 白名单(FSEvents 防抖本来就吃 mtime 抖动),
  改为写入后记录 `(path, content_hash)` 集合,事件到达时哈希一致才忽略;
- `derived_from` 双向追溯:索引 `links` 表提供跳转,frontmatter 冗余一份。

### 3.2 索引(`.index/index.sqlite`,可重建缓存)

```sql
documents(id TEXT PK, path TEXT, title TEXT, source_type TEXT, source TEXT,
          created INT, content_hash TEXT, language TEXT, category TEXT,
          status TEXT, generated INT, kind TEXT, enriched_by TEXT,
          embedding_model TEXT, indexed_at INT)
chunks(id INTEGER PK, doc_id TEXT, ordinal INT, text TEXT, dim INT)
chunks_fts(doc_id, chunk_id, tokens)          -- FTS5,写入前 NLTokenizer 分词(§5.3)
vectors(chunk_id INTEGER PK, model TEXT, vec BLOB)   -- int8 量化;启动时装载成常驻矩阵
tags(id PK, doc_id, tag)                      -- categories 同理
links(src TEXT, dst TEXT, kind TEXT)
jobs(id PK, doc_id, stage TEXT, state TEXT, attempts INT,
     next_at INT, payload TEXT)               -- 持久化队列:convert/enrich/embed 全覆盖,
                                              -- agent 另存步骤检查点(payload)
corrections(id PK, doc_id, field TEXT, old TEXT, new TEXT, at INT)
usage(day TEXT, capability TEXT, calls INT, tokens INT)
```

- **嵌入缓存独立成文件** `.index/embcache.sqlite`(chunk 文本哈希 + 模型 id → 向量):
  删 `index.sqlite` 重建时**先查缓存**,未命中才调模型;重建前 UI 显示
  "需嵌入 N 块 / 命中 M 块"的预估;iCloud 多设备各自命中自己的缓存,不重复花钱。
- **重建一致性测试**覆盖两条路径:缓存全命中、缓存全未命中,断言文档集合、
  FTS 召回、向量排序一致。
- **不同嵌入模型不混索引**:`embedding_model` 写进 frontmatter、documents 表与
  embcache;不一致 → 提示"重建索引"。
- **iCloud "优化存储"**:读取前 `getResourceValue(.urlForBookmarkKey/.isDownloadable)`
  检查占位符,占位则触发下载或显示"未下载"态(所有 Library 读取走同一入口)。

### 3.3 剪贴板历史(独立 SQLite:`.index/clipboard.sqlite`)

条目:`id, kind(text/rich/image/file/url), text, types, file_ref, bytes, pinned,
created, origin(采集/转换结果)`。大对象落盘 `.index/clipboard-blobs/`。
独立文件:清空历史、隐私排除都不碰知识库索引。

---

## 4. 引擎协议扩展

```
Swift → engine:  ping | convert | fetch | cancel          (都带 id)
engine → Swift:  pong | result | progress | fragment | log | usage | error | cancelled
```

- **并发模型**:主循环只读行、派发;每任务一线程(converters 是阻塞 subprocess/HTTP);
  stdout 全局写锁。在途上限可配(默认 4)。
- **`usage` 事件(v2)**:转换器内部的模型调用(vision OCR、转写、summarize)
  上报 `{capability, model, calls, tokens_est}`;Swift Gateway 统一记账进 `usage`
  表、进预算。**取消穿透**:cancel 标志随任务下发,转换器在步骤间隙(OCR 逐页、
  转写分段)检查,尽力停。
- **`cancel`**:worker 步骤间隙检查,回答 `cancelled`;`jobs` 同步标记。
- **fragment/log**:fetch 与批量任务流式事件,按 `id` 归路;UI 显示进度。
- **健康监测**:Swift 每 30s `ping`;超时或退出 → 重启引擎、在途任务凭 `jobs`
  重放(enrich/embed 有 embcache 不重复花钱;convert 幂等按 content_hash;
  **agent 不重放**——见下)。
- **崩溃重放的分型(v2,反馈 §10.8)**:
  - convert/enrich/embed:凭 `jobs` + 缓存幂等重放;
  - **agent 任务按步骤检查点**(payload 存已完成步与已得 fragment),重放从
    断点续,不重新联网;检查点也坏了 → 标记失败,用户决定是否重试;
  - **拖入的转换任务从内存 Queue 迁入 `jobs` 表**:应用崩溃不丢队列(现有
    `Queue.swift` 接口保留,存储换后端)。
- **兼容**:旧 `convert` 语义不变;`NOTCH_DEBUG_*` 钩子保留。

### enrich / embed / ask 放哪一侧?(需求 §10 的开放问题)

**结论:Swift 侧 ModelGateway;引擎只留转换器内部的模型调用(经 usage 上报)。**

1. Indexer 是 Swift 后台服务,富文本/分块数据本就在 Swift 手里;
2. **预算与用量只记一处**(v2 补全:转换器用量经 `usage` 事件汇入,预算不再失真);
3. 供应商配置两侧读**同一份** settings.json 与 Keychain service;
4. `ask` 是"检索 + 一次 chat",检索在 Swift 索引里,放 Swift 最短路径。

---

## 5. 技术选型与理由

### 5.1 SQLite 访问:裸 `import SQLite3`(GRDB 与 SwiftData 均否)

- 仓库传统零第三方依赖;系统 SQLite 3.54 自带 FTS5;
- SwiftData 原本被宏插件判死;**Xcode 签出 license 后复核**——但即使宏解禁,
  剪贴板/索引需要 FTS5 虚表、自定义迁移与逐句 SQL 控制,SwiftData 的封装收益
  小于代价,**维持裸封装**(~200 行 `DB.swift`);接口隔离在 IndexStore 后,
  痛了可局部换 GRDB。

### 5.2 向量检索:常驻内存量化矩阵(否掉首发 sqlite-vec)

- sqlite-vec 是 loadable extension(dylib 随包 + 加载失败路径),项目年轻;
- 目标 ≤10 万 chunk:int8 量化 768 维 ≈ 0.75KB/chunk ≈ 75MB,**启动时一次性
  装载为连续矩阵**(v2,反馈 §10.11:不逐查询读 BLOB),之后**增量更新**
  (新块追加、删块标记),查询 = SIMD 点积扫描,目标 <200ms;
- 矩阵从 `vectors` 表装载;表是持久层,矩阵是缓存,删了随时重载;
- 接口隔离在 `VectorStore` 协议后,超标再换 sqlite-vec/HNSW,不动上层;
- 反量化回 f32 计算召回,与全 f32 排序差异 bench 实测(目标 <1%)。

### 5.3 FTS5 的 CJK 分词(v2,反馈 §10.1)

默认 `unicode61` 不切 CJK,连续汉字是一个词,搜子串命不中。选型:

- **写入侧 + 查询侧都用 `NLTokenizer`(`.semantic`/`.word` 模式,支持中日文)
  预分词**,token 以空格拼接后写入 FTS5 普通列;查询同样分词后 OR/AND 组合。
  好处:分词质量高、索引小、可做词干;代价:分词器版本升级可能改变切分
  → 重建索引即可(缓存命中,便宜)。
- trigram 分词器作对照基准进 bench:实现零成本,但**两字中文词漏召**(需
  ≥3 字符查询),不做主力。
- **bench 加中日文样本与召回测试**:固定语料 + 查询集,断言召回率 ≥ 阈值;
  NLTokenizer 与 trigram 各跑一遍,数字进阶段 1 验收。

### 5.4 其他

- **ULID**:自写(Crockford base32,48bit 毫秒 + 80bit 随机);
- **热键**:Carbon `RegisterEventHotKey`(⌥⌘V,不需辅助功能权限);
- **FSEvents**:防抖 2s;自写入按 `(path, content_hash)` 识别(§3.1);
- **前台 QoS**:Indexer/Consolidator `.utility` 后台队列;
- **注入防护**:统一入口 `Gateway.chatStructured(system:, data:, schema:)` —
  系统提示声明"数据非指令" + 定界标记包裹 + JSON schema 校验,失败重试一次
  再降级。**Swift 侧统一后,agent 编排也在 Swift,v1 "两侧共用"的空头支票兑现**;
  引擎侧 fetch 提取是纯文本处理,不过模型。

### 5.5 线程模型(step 2d.5 B)

后台 Indexer 与搜索、提问、回收站、清理会同时运行,共享一个 SQLite 连接和
一份常驻向量矩阵。约定如下(验收:`concurrencytest`,含 Thread Sanitizer):

- **数据库串行化**:`DB` 内部用一把**递归锁**(`NSRecursiveLock`)罩住所有
  连接访问——`exec`/`stmt` 准备/`each`/`run`/`reset`/`lastInsertRowId`/
  `transaction`。选递归锁而非串行 GCD 队列,是因为 `transaction { db in … }`
  的闭包会在**同一线程**再入 `db.exec`/`db.stmt`,普通串行队列会死锁;递归锁
  给出同等的串行化保证(事务绝不交错;`lastInsertRowId` 总在产生它的那段
  临界区内读取),且保持同步 API 不变。事务体整体在一个临界区内开始和提交。
- **向量矩阵读写保护**:`ResidentVectorStore` 用 `pthread_rwlock`——
  `topK`/`scores`/`stats` 全程持**读锁**扫描,`set`/`remove`/`loadAll` 持
  **写锁**。读期间不会被 swap-pop 或行更新破坏;读与读并发,写与任何操作
  互斥。选 rwlock 而非 `os_unfair_lock`,是为了让并发搜索不互相串行化。
- **锁序**:两把锁从不嵌套持有——调用方(如 `SearchService`)先做完数据库
  读取、释放,再去扫向量矩阵。不存在循环等待,故无死锁。
- **线程边界**:UI(主线程)**不直接碰数据库**;搜索、提问、清理、入库一律
  在后台队列执行,结果经 `DispatchQueue.main.async` 回主线程刷新。
- **ModelGateway**:`providers` 字典只在启动期 `setProvider` 写入,运行期只
  读;用量计数走 `DB`(已被上面的锁串行化)。

---

## 6. §12 逐条回答(v2)

**1. 商业化与授权** — **官网直发优先**(Developer ID + 公证 + DMG,
Paddle/LemonSqueezy 许可证 key)。沙盒伤子进程引擎、监视任意文件夹。
授权校验在 `LicenseVerifying` 协议后(离线验签 + 宽限期),**首版不收费、无购买 UI**。

**2. 模型接入默认体验** — **首启引导 + 供应商预设**(Ollama / LM Studio /
OpenAI 兼容云 / 自定义),模板 + "测试连接"。全空 = 纯 FTS5 模式可用。
托管服务扩展点 = `ModelProvider` 协议本身。

**3. 嵌入模型** — 默认推荐**本地 OpenAI 兼容服务**(零成本、隐私好);云端可选。
`NLEmbedding` 系统兜底:实测后定,效果有限则仅作最后兜底并 UI 标注。
向量与模型绑定 + embcache + 重建流程(§3.2)。

**4. Agent 联网检索** — `SearchProvider` 协议,首发 **SearXNG**(自建)与
**Tavily**(云)两个实现。**首发只做订阅监测**;主题调研同阶段实现、flag 隐藏。

**5. 分类体系** — **AI 生成 + 纠正演进**;categories + corrections 驱动增强
prompt 示例;不做"空间/项目"(虚拟文件夹 + 标签覆盖需求)。

**6. 原始文件副本** — 默认**不保留**;每来源"保留原件"开关 + 占用显示。

**7. 引擎体积与分发(v2 改随包分发,反馈 §10.6)** — **随包分发**:
python-build-standalone 独立解释器 + 预建 venv(现 43MB)进 bundle,首启零网络、
签名公证简单、支持成本低。可选组件(whisper 模型 ~1.5GB、ffmpeg/poppler/yt-dlp)
维持"按需下载 + 可读报错"。前后体积对比数字进阶段 1 验收。

**8. 界面语言** — 首发**中英**;字符串阶段 1 起进集中目录(`Strings.swift`);
日文后排。

**9. Markdown 渲染的外泄面(v2 新增,反馈 §10.7)** — 问答/摘要渲染:
**不自动加载任何远程资源**(远程图片不取,点击前确认);链接点击走确认;
`ask` 提示声明**检索片段是不可信数据**(入库的恶意网页内容长期影响后续问答);
UI 给答案标注来源与 `kind`(原文/摘录/AI 概括/AI 整合);
`category`/`tags` 入库前**长度与字符集净化**(截断 + 控制字符/分隔符剔除)。

---

## 7. 测试与性能目标

| 类别 | 用例 | 阶段 |
|---|---|---|
| 索引重建一致性 | 建 N 篇 → 索引 → 删库重建 → 集合/FTS/向量排序一致;**embcache 命中与未命中两条路径都测** | 1 |
| frontmatter 往返 | 未知字段/多行值/中文标点 → 读改写读,逐字相等;正文哈希不变 | 1 |
| 幂等恢复 | 杀引擎 → 重启 → jobs 续跑,convert/enrich 不重复;agent 从检查点续 | 1/6 |
| **FTS 中日文召回** | 固定语料 + 查询集,NLTokenizer vs trigram 召回率对比,≥ 阈值 | 1 |
| **zip 对抗** | 含 `../` 条目、符号链接的 zip:不越界、不解到 Library 外 | 1 |
| 分类纠正采纳 | 纠正 c1 → 相似文档分类跟随(可复现例) | 2 |
| **ask 引用校验** | 答案引用必须来自检索结果;**得分低于阈值直接拒答**("知识库里没有相关内容") | 2 |
| 原文不可改写 | 任意管道跑完含主题笔记,原文 content_hash 不变 | 5 |
| 提示注入对抗 | 恶意网页/文档:不改行为、不污染摘要/分类/问答、无额外外发请求 | 6(1 起搭框架) |
| 剪贴板 | 隐私标记不记录;自写不重采;清空后库与 blob 都清 | 3 |
| 转换器 | 现有样本测试保留;新增 fetch 样本 | 各阶段 |
| 性能 bench | `NotchDrop bench`:1 万文档/10 万 chunk:FTS(含中日文)<100ms、向量扫描 <200ms、重建(缓存命中)耗时 | 1 立基准 |

CLI 扩展:`index`、`rebuild-index`、`bench`、`search <query>`——无 UI 也能验收。

## 8. 需法务确认(不自行下结论)

- 隐私政策:数据处理方 = 用户配置的供应商;是否仍需托管方隐私政策页;
- 日本 APPI 下本地存储 + BYOK 的责任边界;
- Paddle/LemonSqueezy 作为收款/许可方的披露要求;
- 抓取内容入库的版权标注建议(fragment 已带 source_url + fetched_at)。

## 9. 阶段映射(执行 §11)

- **阶段 0**:刘海重写(已完成,独立提交)。
- **阶段 1**:遗留清理(§1 三项)+ **zip 路径穿越防护与对抗测试** +
  LibraryStore(往返保全)/ULID/IndexStore(**NLTokenizer 分词**)/EmbeddingCache/
  VectorStore(常驻矩阵)/ModelGateway(能力扩展、预算、usage 记账、测试连接)/
  Indexer 管道(jobs 覆盖 convert)/DragSource 改写入 inbox + 保留"仅保存 .md"/
  协议并发 + usage/cancel 基础/**引擎随包分发**/Strings 目录。
- **阶段 2**:主窗口、混合检索(FTS5+向量融合)、带引用提问(**拒答阈值 +
  引用校验**)、Markdown 安全渲染、手动笔记、待整理/纠正、存储面板、trash。
- **阶段 3**:剪贴板(可与 2 并行)。
- **阶段 4**:监视文件夹、订阅、fetch 工具、调度补跑、cancel/fragment 全量。
- **阶段 5**:Consolidator(聚类、主题笔记草稿、双向引用)。
- **阶段 6**:**AgentOrchestrator(Swift 编排、步骤检查点)**、SearchProvider、
  预算合规、对抗测试收口。

每阶段:变更说明 + 运行/测试方法 + 已知限制 + 下阶段前置,随提交说明给出。

---

## 10. v1 反馈对照(v2 落点)

| # | 反馈 | 落点 |
|---|---|---|
| 1 | FTS5 中文搜不到 | §5.3 NLTokenizer 预分词 + bench 召回测试;trigram 作对照 |
| 2 | 重建重嵌花钱 | §3.2 EmbeddingCache 独立文件 + 重建前预估 + 命中/未命中双路径测试 |
| 3 | 模型调用两侧分裂 | §2/§4/§5.4:agent 编排移 Swift;转换器用量经 `usage` 事件上报统一记账;注入防护单点实现 |
| 4 | frontmatter 往返 | §3.1:未知字段保全、正文哈希、原子替换、写前校验、`(path,hash)` 自写识别、往返测试 |
| 5 | zip 路径穿越没排阶段 | §9 阶段 1 + §7 对抗测试(`../`、symlink) |
| 6 | 引擎随包分发 | §12.7:python-build-standalone + 预建 venv 进 bundle |
| 7 | Markdown 外泄 | §6.9:远程资源不自动加载、链接确认、ask 声明片段不可信、字段净化 |
| 8 | jobs 重放不适配全部任务 | §4:agent 步骤检查点/标记失败;convert 迁出内存 Queue 入 jobs |
| 9 | 向量常驻内存 | §5.2:启动装载连续矩阵 + 增量更新 |
| 10 | iCloud 占位符 | §3.2:统一读取入口处理 downloadable |
| 11 | ask 引用校验与拒答 | §7:引用必须来自检索结果 + 得分阈值拒答 |
| — | Xcode 已装 | §1 补充发现 1 + §5.1:license 签出后复核宏,维持裸 SQLite3 结论不变 |