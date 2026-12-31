# NotchDrop 交接文档

写给接手的 Claude 会话。更新时间：2026-12-31。

## 1. 一分钟了解

- 仓库：git@github.com:lovsld/transer.git（公开）
- 产品：拖文件到 Mac 刘海 → 转成 Markdown → 进入本地知识库 → 搜索和提问。详见 README.md
- 现在做的事：S1–S6 修复阶段。全部完成前不加新功能
- 当前位置：S1，第 2 轮 review 意见待处理

| 分支 | 提交 | 说明 |
|---|---|---|
| main | 17889bb | 修复阶段的基线，不含 S1 |
| stage/s1-services | c8ff53f | S1 及第 1 轮修改，未合并 |

开始前先 `git fetch`，确认远端是否已有更新的提交。有的话，以仓库里最新的 `docs/handoff/` 记录为准。

## 2. 先读这些

1. 本文件
2. README.md
3. docs/WORK_GUIDE.md：任务、验收标准、编码要求、禁止事项
4. docs/handoff/s1.md：S1 做了什么，以及第 1 轮的回应
5. docs/DESIGN_RAG.md：按需查阅，部分内容已过时

第 2 轮 review 的全文在本文附录（另存为 docs/handoff/s1-review-2.md）。

## 3. 协作方式

三个角色：

- 用户：在会话之间转交，决定是否通过、合并和推进。
- 开发会话：在 Mac 上写代码、跑测试、推送阶段分支。
- review 会话：对照验收标准审查，给出「通过」或修改清单。

每个阶段的循环：

建分支 stage/sN-xxx → 先写失败测试 → 修复 → 完整测试
→ 写 docs/handoff/sN.md → 推送 → 停下
→ review → 有意见就追加提交再推送 → 用户确认通过 → 合并 → 下一阶段

硬性规则：

- 不直接推 main，不强推，不改写已推送的历史。
- 用户没有明确说「通过」，不合并，也不开始下一阶段。
- 发现范围外的问题，记进交接文件，不顺手改。
- 测试只用临时目录，不碰用户真实的知识库、设置和钥匙串。
- 没跑过的就写「未验证」，不能写成通过。

与用户沟通用简体中文，先说结论，用词平实。

## 4. 下一步

如果你是开发会话

1. 切到 stage/s1-services，确认工作区干净。
2. 如果仓库里还没有，把 README.md、docs/HANDOFF.md 和第 2 轮意见提交进去。第 2 轮意见可以从附录取出，存为 docs/handoff/s1-review-2.md。
3. 跑一次 ./scripts/test_all.sh 作为基线。
4. 按附录逐条处理。每个必改项先写会失败的测试。
5. 跑完整测试和 TSan，在 docs/handoff/s1.md 追加「第 2 轮 review 回应」。
6. 推送，报告提交号，停下。

4 个必改项概要：

| # | 问题 | 位置 |
|---|---|---|
| 1 | 索引打不开时，写文件的对象被提前释放，转换结果丢失 | NotchController.wireLibrary |
| 2 | 写入失败的提示刚显示就被清掉 | IndexScheduler.pass、refreshAfterIndexing |
| 3 | 换嵌入模型的切换不是原子的，并发测试也没覆盖到 | AppServices、ModelGateway、VectorStore、IndexerService |
| 4 | 睡眠后，过期的唤醒会挡住新的重试 | IndexScheduler.scheduleWake |

如果你是 review 会话

1. 拉取最新提交，用 `git diff c8ff53f..origin/stage/s1-services` 只看新增改动。
2. 逐条对照附录，既看是否修好，也看修复有没有带来新问题。
3. 重点检查测试是否真的走到目标路径。前两轮都出现过「测试通过，但没有测到」的情况。
4. 给出明确结论：通过，或修改清单。清单分「必改」「应改」「小问题」，每条写清位置、现象、要求和测试方法。

S1 通过的条件：4 个必改项都修好，应改项已处理或有合理说明，没有新的严重问题。

## 5. S1 已确认没问题的部分

不需要重新审查，除非后续改动碰到它们：

- 应用运行路径只有 AppServices 创建真实索引。
- 删除文档时先删向量再删分块；启动时先清孤儿向量，再加载矩阵。
- 永久失败的文档不再被自动复活，5 次后停止。
- 任务表写入失败时，调度循环会停下。
- file 模式下知识库仍能打开。
- 入库后，浏览列表保留已加载的页数。
- 验收测试通过调度器和界面动作驱动。
- 侧栏计数的状态只在主线程读写。

## 6. 之后的阶段

完整要求见 docs/WORK_GUIDE.md。这里只列容易忽略的重点。

S2 队列与引擎

- 引擎崩溃后 Queue.running 不会复位，整个队列会卡住。
- EngineClient 重启时复用旧 Pipe，是否会出错需要先在本机验证。

S3 数据安全

- 不要先启用自动清理。 去重丢进回收站的文件没有写 trashed_at，会退回使用文件修改时间，旧文件可能被立即永久删除。必须先补时间戳。
- corrections 只存在数据库里，重建时不能清空。

S4 设置与打包

- build/vendor 只要存在 trafilatura 目录就会跳过安装，所以新增依赖后旧缓存不会更新。
- 引擎通过 security 命令读取密钥，可能弹出授权框或超时，需要实测。

S5 转换器

- MAX_DEPTH = 3 目前不起作用，8 层嵌套仍会全部展开（已复现）。

S6 收尾

- README 已提前写好，S6 只需更新，不必重写。
- 迁移测试时要逐条对应旧断言，不能丢失覆盖。

尚未列入 WORK_GUIDE 的发现

写 README 核对代码时新发现，建议并入对应阶段：

| 问题 | 建议阶段 |
|---|---|
| ask_vector_threshold、ask_bm25_threshold、search_min_cosine 写进设置文件也不生效，未标定时始终用内置默认值 | S4 |
| output_dir 没有任何代码使用 | S4 |
| 转写模式的默认值不一致：没有设置文件时是 local，用设置窗口保存后变成 cloud，而且界面上没有这个选项 | S4 |
| rebuild-index 不扫描 archive/，重建后已归档文档不在索引里 | S3 |
| index、rebuild-index 在应用运行时执行，会绕过应用内的锁，矩阵也不会同步 | S3 或 S6 |
| NoteService 已实现并有测试，但界面上没有入口 | 功能阶段再定 |

## 7. 环境说明

- 开发必须在 Apple Silicon Mac 上进行。docs/handoff/s1.md 记录的环境是 macOS 27.0、Xcode 27.3，并通过 DEVELOPER_DIR 指定 Xcode。
- 开发时需要设置 NOTCH_ENGINE_DIR="$PWD/engine"，否则会去找 ~/notch-drop/engine。
- Linux 环境不能编译 Swift 部分，只能读代码、跑引擎测试，或把逻辑移植成脚本模拟。

## 8. 证据的可信程度

前两轮 review 在 Linux 上进行，没有编译或运行过 Swift。

- 实际运行复现：压缩包深度和大小限制失效；引擎遇到空行或坏 JSON 退出；取消排队任务无效。
- 移植成脚本模拟：唤醒被漏掉、无限重试、写入失败死循环、睡眠后延迟重试；删除顺序导致的残留向量用 SQLite 验证过。
- 只读代码得出：第 2 轮必改 1、2、3，以及 S2–S4 的大部分问题。
- 开发会话的报告：swift test 42/42、test_all.sh 全绿、TSan 零告警。review 会话没有独立验证。

任何一条与实际不符时，以实际运行结果为准，并记录证据。