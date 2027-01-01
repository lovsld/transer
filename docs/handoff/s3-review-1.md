# S3 review 意见（第 1 轮）

- 审查对象：`stage/s3-data` @ `7bc65b7`，差异范围 `origin/main..7bc65b7`
- 结论：**暂不通过。** 有一条路径会永久删除用户要保留的文件；另有三项 S3 要求没做到。

## 独立验证

| 项目 | 结果 |
|---|---|
| `./scripts/test_all.sh` | `TEST_ALL OK`（Swift 111/111） |
| S3 测试连跑 10 次 | 0 失败 |
| TSan `concurrencytest` | 0 告警 |
| TSan `swift test` | 111/111 过，57 条告警；不涉及 `KnowledgeBaseModel` 的 2 条在旧测试里 |
| 去掉 5 道保护（目录围栏、时间戳、原文件检查、两份都要、读不到分类） | 每个都有测试变红 |
| 跑测试前后真实目录 | 没有变化 |
| 参考测试 `S3Round1Tests.swift` | 5 条全部失败 |

## 按这个顺序做，一次一项

### 必改 1：设置文件损坏时仍会永久删除

位置：`SettingsStore.load()` → `AppServices` → `startTrashAutoClean`

`load()` 解析失败时返回默认值。用户设的 `trash_retention_days: 0`（永不清理），只要文件里另一个字段类型写错，就变成 30 天，启动时直接删。实测删掉了。`library_dir` 同样丢失，清理的会是默认知识库的回收站。

要求：区分“文件不存在”和“文件损坏”。损坏时不启动自动清理，界面给提示，不覆盖原文件。
测试：`testBrokenSettingsNeverPurges`。

### 必改 2：第一次启用时，旧文件会立即删除

用户确认的默认做法是“从启用那天重新计 30 天”。现在只有没时间戳的文件重新计时，已有 `trashed_at` 且超过 30 天的，第一次启动就删。
要求：记下自动清理首次启用的时间（例如 `meta` 表），到期按 `max(trashed_at, 启用时间)` 计算。
测试：`testFirstEnableGivesOldTrashAFreshWindow`。

### 必改 3：Finder 删除后重投，旧索引行还在

位置：`IndexerService.process` 判重处

新文件正常入库了，但旧行没清，搜索会返回一条指向不存在文件的结果（实测）。
要求：只有确认原文件不存在（`.missing`）时清旧索引和向量；读不到（`.inaccessible`）时不清、不判重，任务稍后重试。两种情况分别写测试。
测试：`testFinderDeleteThenRedropLeavesNoGhost`。

### 必改 4：知识库整个移走时，悄悄建了一个空库

位置：`LibraryStore.ensureDirs`、`AppServices.init`

根目录不存在一律按“第一次使用”处理。子目录缺失时只写调试日志，`libraryDirsMissing` 没有任何界面代码读它，注释却写着界面会提示。
要求：在知识库之外（应用支持目录）记下用过的库路径；路径记过而现在不在时，不新建，界面提示。子目录缺失也显示到知识库窗口。
测试：`testMovedLibraryIsNotReplacedByAnEmptyOne`，再加一条断言提示文字出现在模型上。

### 应改 5：`index` 命令没有拿进程锁

只有 `rebuild-index` 拿了。
测试：`testIndexCommandRefusesWhileTheLockIsHeld`。

### 应改 6：恢复时清字段失败，文档两头落空

位置：`TrashService.restore`

`moveItem` 成功后 `clearTrashFields` 抛错就直接 `return false`，文件已离开回收站，也没入队。这条是读代码得出的。
要求：和入队失败一样移回回收站。做不出确定性测试就在交接里写“未测”。

## 交回时

本文存为 `docs/handoff/s3-review-1.md`，参考测试放进 `Tests/NotchDropTests/`，在 `s3.md` 追加“第 1 轮 review 回应”。参考测试只在假主目录跑。追加提交，推送后停下。
