# S1 review 意见（第 3 轮）

- 审查对象：`stage/s1-services` @ `124998a`，差异范围 `c8ff53f..124998a`
- 结论：**暂不通过，再做一小轮。** 第 2 轮的 4 个必改项，正式代码都已改对。没通过的原因有两个：换模型的并发测试抓不到它要防的问题，而且约 10% 概率误报；另外发现一条会让旧文档从向量检索里消失的路径。
- 审查方式：读完整差异；在 Apple Silicon 本机的独立副本里编译、跑测试；把旧缺陷逐个放回去，看测试会不会变红；用探针复现新问题。

## 独立验证结果

| 项目 | 结果 |
|---|---|
| `swift test` | 53/53 通过 |
| `./scripts/test_all.sh` | `TEST_ALL OK` |
| TSan `concurrencytest` | 0 告警 |
| TSan `swift test` | 53/53 用例通过，49 条告警（交接写 48 条）。来源见应改 5 |
| `ServicesTests` 连跑 60 次，代码未改动 | **失败 6 次**，都是同一条并发测试 |

## 第 2 轮各项状态

| 项 | 正式代码 | 测试 |
|---|---|---|
| 必改 1 离线写入 | 已修 | 抓不到原缺陷，见应改 6 |
| 必改 2 提示被清掉 | 已修 | 能抓到模型层的回退，抓不到接线的回退，见应改 6 |
| 必改 3 换模型 | a–d 已修；另有一条遗漏，见必改 2 | **a、c、d 都抓不到**，见必改 1 |
| 必改 4 过期唤醒 | 已修 | 有效。放回旧缺陷会变红 |
| 应改 5 主线程写库 | 已修 | 没有专门的测试，可接受 |
| 应改 6 重复任务 | 已修 | 有对应测试 |
| 应改 7 刷新列表 | 已修 | 搜索页数有效；「只有失败时不刷新」抓不到，见应改 6 |
| 应改 8 模型名 | 已修 | 测试里模型没有切换过，见小问题 |
| 小问题三项 | 已修 | 基本有效 |

放回旧缺陷后的结果（正式代码改回旧写法，跑现有 `ServicesTests`）：

| 放回的缺陷 | 现有测试 | 参考测试 |
|---|---|---|
| `reloadMatrix` 不加 `critical`（3a） | 8 次全绿 | 3/3 变红 |
| `provider()` 锁外构造（3c） | 8 次全绿 | 3/3 变红 |
| 搜索不核对模型（3d） | 8 次全绿 | 3/3 变红 |
| 入库写入不核对模型（3b） | 8 次里红 1 次，无法与误报区分 | 3/3 变红 |
| 离线写入改回 `[weak lib]` | 目标测试仍是绿的 | 3/3 变红 |
| 接线处丢掉 `writeError` | 绿 | 3/3 变红 |
| 只有失败时也刷新列表 | 绿 | 3/3 变红 |

参考测试在 `S1Round3Tests.swift`，共 10 条，可以直接放进 `Tests/NotchDropTests/`。在 `124998a` 上 7 条通过、3 条失败，失败的正好对应必改 2、应改 3、应改 5。

---

## 必改

### 1. 换模型的并发测试抓不到目标缺陷，还会误报

位置：`ServicesTests.testApplySettingsConcurrentWithIndexingAndSearch`

现象：
- 见上表，第 2 轮要防的 a、c、d 放回去后，测试照样通过。
- 代码不动，60 次失败 6 次，报 `the vector side of search actually ran`。原因是 200 次搜索可能在文档入库之前就跑完了，这时库里没有向量，搜索只走全文。
- 结尾的「矩阵与数据库一致」有时在比较两个空集合。文档按 m2 入库、最后停在 m1 时，两边都是 0，断言照样成立。30 次里出现 1 次。
- `AppServices.init` 已经缓存了真实的 provider，之后才设置 `providerFactory`，所以第一轮入库可能真的去连 `http://a.test`。

要求：
- 每条竞争用信号量固定时序，单独写一条测试，不靠循环次数。可以直接采用参考测试里的 `testReloadMatrixWaitsForCritical`、`testProviderBuildNeverInstallsStaleConfig`、`testSearchDropsVectorSideAfterSwitch`、`testModelSwitchMidDocument`。
- 原来的压力测试保留给 TSan 用，但要先同步入库一篇文档，再开始并发；设置 `providerFactory` 后调用一次 `updateSettings`，丢掉已缓存的 provider；结尾断言比较的行数大于 0。

验收：连跑 100 次 0 失败；把 a、b、c、d 逐个放回去，每个都有测试变红。把变红的输出写进交接文件。

### 2. 清空嵌入配置再填回同一个模型，旧文档会从向量检索里消失

位置：`AppServices.applySettings` 的 `if newModel != vectors.currentModel`，以及 `IndexerService` 里的 `adoptModelIfEmpty`

已稳定复现：
1. 库里有 5 篇 m1 文档，第 6 篇正在请求嵌入。
2. 用户清空嵌入配置。矩阵清空，模型名变成空。
3. 第 6 篇的请求返回，`adoptModelIfEmpty("m1")` 让空矩阵重新认领 m1，写入 1 条向量。
4. 用户填回 m1。矩阵模型已经是 m1，于是跳过重载。

结果：数据库有 6 条 m1 向量，矩阵只有 1 条。前 5 篇搜不到向量结果，没有任何提示，重启才恢复。

现在的设置界面没有嵌入配置，只有手动改 `settings.json` 再点保存才会遇到。S4 加上界面后，普通操作就会触发，所以放在 S1 修。

要求：判断是否重载时，还要与切换前网关的模型比较。下面的改法我试过，参考测试转绿，`ServicesTests` 连跑 5 次全部通过：

```swift
let oldModel = gateway.provider("embedding").model
gateway.updateSettings(s)
// …
if newModel != oldModel || newModel != vectors.currentModel { reloadMatrix(model: newModel) }
```

测试：`testClearThenReenterSameModel`。

---

## 应改（本轮一起处理）

### 3. 恢复文档时入队失败，文档会从界面上彻底消失

位置：`TrashService.restore`

文件先移回 `library/`，再写任务表。写入失败时返回 `false`，但文件已经离开回收站，索引里也没有它。注释说「下次 sweepAll 会重新入队」，实际不成立：应用从不调用 `sweepAll`，而且 `sweepAll` 只收正文哈希变过的文件。实测恢复写入后再触发调度、手动 `sweepAll`、重新启动，文档都没有回到索引里。

要求：入队失败就把文件移回回收站原位置，并保留 `trashed_from` 和 `trashed_at`；`restoreTrashed` 收到 `false` 时给用户提示。注释改成实际行为。
测试：`testRestoreEnqueueFailureKeepsDocInTrash`。

`NoteService.editBody` 的注释有同样的错误，但它目前没有界面入口，改注释即可。

### 4. 没过期的唤醒在睡眠后会晚到

位置：`IndexScheduler.wakeScheduler` 的默认实现

第 2 轮修的是「已过期」的唤醒。没过期的还有问题：18:00 预算用完，唤醒排在零点；19:00 到 23:00 睡眠；醒来后零点还没到，新的排定与旧的时间相同，于是保留旧定时器，而旧定时器少走了 4 小时，会拖到 04:00 才触发。这一条是读代码得出的，没有实测真实睡眠。

要求：改用 `asyncAfter(wallDeadline:)`，它按实际时间走。

### 5. 详情页的状态在后台线程写入，不是测试伪影

位置：`KnowledgeBaseModel.selectDoc`

`s1.md` 说 TSan 告警都来自测试里同步执行的 `dispatchMain`，正式环境读写在同一线程。对 `detailTitle`、`detailBlocks`、`detailScrollRange` 不成立：`bgQueue` 里直接读 `selectedDocId`，再调用 `applyDetail`，没有经过 `dispatchMain`。用默认配置实测，写入时 `Thread.isMainThread == false`。

这是 S1 之前就有的问题，但属于 S1 的线程规则，改动只有几行。

要求：把 `guard self.selectedDocId == id` 和 `applyDetail` 一起放进 `dispatchMain`；更正 `s1.md` 的说法。
测试：`testDetailIsWrittenOnMainThread`。改完重跑 TSan，列出剩余告警的字段和原因。

### 6. 三条测试没有走到目标路径

| 测试 | 原因 | 改法 |
|---|---|---|
| `testOfflineResultWriterLibraryModeGoesToInbox` | 测试自己一直持有 `lib`，弱引用也不会失效 | `testOfflineWriterOwnsItsStore`：只让闭包持有 |
| `testWriteFailureBannerSurvivesPass` | 调用 `wireIndexingToKB` 之后又整个替换了 `onPass` 和 `onError`，测的是测试自己的接线 | `testBannerThroughProductionWiring`：包住原回调，不替换 |
| `testRefreshAfterIndexingKeepsBrowsePages` 的失败轮断言 | 刷新前后都是 50 条，刷没刷都相等，而且没等异步结果 | `testFailedPassDoesNotReloadBrowse`：先改数据库，再看列表有没有变 |

---

## 小问题

- `testFrontmatterRecordsTheEmbedModelUsedForVectors` 全程只有一个模型，改动前也会通过。代码本身没问题，请在交接里写明「未覆盖中途切换」。
- `reloadSearchPreservingPages`：如果「加载更多」还没返回时开始刷新，刷新会按旧页数覆盖，列表缩回一页。再点一次就能恢复。可以在主线程落地时比较 `loadedPages`，变了就重新取。
- `reloadMatrix` 读库失败时只写调试日志，矩阵留空且不会再重载。建议走 `indexerError` 提示。
- `retryFailedJob` 的「检查」和「更新」是两条语句，建议放进同一个 `db.critical`。
- `s1.md` 写「新增 10 例」，括号里列了 12 项，实际从 42 增加到 53，是 11 例。请改正。
- README 开头写着按 `c8ff53f` 编写，S1 合并时一起更新。

## 交回时

在 `docs/handoff/s1.md` 追加「第 3 轮 review 回应」，写明提交号、放回旧缺陷时的失败输出、100 次连跑结果。追加提交，推送后停下。

以上 2 个必改项和 4 个应改项处理完，S1 就可以合并。下一轮只看这几处，不再扩大范围。
