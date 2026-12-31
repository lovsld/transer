# NotchDrop 交接文档

写给接手的 Claude 会话。更新时间：2026-12-31。

## 1. 一分钟了解

- 仓库：git@github.com:lovsld/transer.git（公开）
- 产品：拖文件到 Mac 刘海 → 转成 Markdown → 进入本地知识库 → 搜索和提问。详见 README.md
- 现在做的事：S1–S6 修复阶段。全部完成前不加新功能
- 当前位置：S1 已合并到 main，下一阶段 S2

| 分支 | 说明 |
|---|---|
| main | 含 S1（通过版本 6e7dac1） |
| stage/s2-engine | S2 工作分支，从最新 main 建立 |

开始前先 `git fetch`，确认远端是否已有更新的提交。有的话，以仓库里最新的 `docs/handoff/` 记录为准。

## 2. 先读这些

1. 本文件
2. README.md
3. docs/WORK_GUIDE.md：任务、验收标准、编码要求、禁止事项
4. docs/PLAN_S2_S6.md：各阶段的做法、顺序、风险和新发现
5. docs/handoff/：已完成阶段的交接与 review 记录
6. docs/DESIGN_RAG.md：按需查阅，部分内容已过时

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

1. 从最新 main 建 `stage/s2-engine`，跑一次 ./scripts/test_all.sh 作为基线。
2. 按 WORK_GUIDE 的 S2 和 PLAN_S2_S6 第 3 节做。每个缺陷先写会失败的测试。
3. 修完把旧缺陷放回去，确认测试变红，输出写进交接文件。
4. 写 docs/handoff/s2.md，推送，报告提交号，停下。

如果你是 review 会话

1. 用 `git diff origin/main..origin/stage/s2-engine` 审查。
2. 对照验收标准，检查测试是否真的走到目标路径。
3. 给出结论：通过，或「必改」「应改」「小问题」清单。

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
- EngineClient 重启时复用旧 Pipe，已实测会抛 NSFileHandleOperationException，应用直接崩溃。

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

- S1 第 3、4 轮 review 在 Apple Silicon 本机编译、运行过，记录见 docs/handoff/。
- S2–S6 的结论分「已实测」和「读代码」两种，见 PLAN_S2_S6。读代码的部分动手前先用失败测试确认。

任何一条与实际不符时，以实际运行结果为准，并记录证据。
