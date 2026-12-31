# S1 review 意见（第 2 轮）

- 审查对象：stage/s1-services @ c8ff53f
- 结论：还需一轮小修。第 1 轮的方向都改对了，剩下 4 个必改项，范围都不大。
- 审查方式：读完整差异；唤醒逻辑移植到 Python 模拟过睡眠场景。没有编译或运行 Swift，请先用失败测试复现。不成立就附证据说明。

## 第 1 轮各项状态

| 项 | 状态 |
|---|---|
| 1 更早的唤醒 | 原场景已修，睡眠场景仍有遗漏，见必改 4 |
| 2 无限重试 | 已修，重复记录未处理，见应改 6 |
| 3 写入失败死循环 | 循环已停，但提示会立刻消失，见必改 2 |
| 4 网关与矩阵 | 部分修复，见必改 3 |
| 5 浏览被打断 | 浏览分区已修，搜索状态未修全，见应改 7 |
| 6 验收走调度器 | 已修 |
| 7 状态竞争 | 已修 |

小问题：孤儿测试、nowEpoch 已修；索引离线写 inbox 有新 bug，见必改 1。

## 必改

### 1. 索引打不开时，拖入的文件全部转换失败

位置：NotchController.wireLibrary 的离线分支。

lib 是函数内的局部变量，而 queue.resultWriter 用 [weak lib] 捕获它。函数返回后没有人持有 lib，它会被释放，于是每次写入都走到 guard let lib else { throw … }。转换结果直接丢失，比修改前写到旧输出目录更糟。

另外，这个分支没有判断 output_mode。用户选了 file 模式时，也会被写进 inbox。

要求：强引用 lib；file 模式保持原来的输出目录。
测试：把写入函数的装配抽成可测试的函数，覆盖「索引损坏 + library 模式 → 文件真的出现在 inbox」和「索引损坏 + file 模式 → 写到输出目录」。

### 2. 写入失败的提示刚显示就被清掉

位置：IndexScheduler.pass 末尾先调用 onError，再调用 onPass；refreshAfterIndexing 在 moved > 0 时把 indexerError 设为 nil。

retryOrFail、completeJob、markFailed 写入失败时，本轮的 failed 或 processed 已经加了 1，所以 moved > 0，横幅会马上被清空。只有 claimJobs 失败时才能留住。

现有测试只检查了 sched.onError 被调用，没有检查用户最终看到什么。

要求：本轮有 writeError 时不清除提示；只有没有写入错误的一轮才清除。
测试：通过 wireIndexingToKB 装配，注入写入失败，等所有回调结束后断言 model.indexerError 仍在；恢复写入并成功一轮后断言它被清除。

### 3. 换嵌入模型时仍有竞争，而且并发测试没有测到

a) 矩阵切换不是原子的。 reloadMatrix 依次执行清空、查询、加载，没有放在 db.critical 里，会出现：

- 入库线程刚判断完 vectors.model == model，矩阵就被清空切换，随后旧模型的向量写进新矩阵。
- 查询之后、loadAll 之前，新文档写入的向量会被旧快照整体覆盖，要重启才能搜到。同一窗口里删除的文档则会重新出现在矩阵中。

b) vectors.model 的读取没有加锁。 reset 在写锁内修改它，入库线程和 applySettings 直接读，属于数据竞争。topK 读 dim 也在锁外。

c) 网关会装回旧配置。 provider() 先取配置、解锁、构造、再加锁装入。如果中间发生 updateSettings，此时 providers 是空的，旧配置的 provider 会被装进去，并一直用到下次保存设置。applySettings 随后还可能读到旧模型名，因而不切换矩阵。OpenAICompatibleProvider 的构造只是赋值，直接在锁内完成即可。

d) 搜索可能拿旧模型的查询向量去比新矩阵。 维度相同时不会报错，只会给出错误结果。

e) 并发测试没有覆盖目标路径。 testApplySettingsConcurrentWithIndexingAndSearch 在循环里调用 applySettings，第一次就清掉了 StubEmbed。之后的 provider 没有配置 base_url，嵌入处于未配置状态，向量写入、vectors.model 判断和 topK 基本不会执行。所以 TSan 零告警不能说明这里没有问题。

要求：

- 整个切换过程放进 index.db.critical，锁顺序仍是数据库 → 矩阵。
- 把「检查模型 + 写入」「检查模型 + 查询」做成矩阵内的原子操作，例如给 set 和 topK 传入期望的模型名。
- 修复 c。
- 重写并发测试：每次切换后嵌入都保持可用（例如让 provider 的创建方式可注入，按模型名返回同维度的假服务），并断言向量写入和查询确实执行过。结束时检查矩阵内容与数据库中当前模型的向量完全一致。

### 4. 睡眠后，已过期的唤醒会挡住新的重试

位置：scheduleWake 的 guard epoch < wakeEpoch。

定时器用的是 DispatchTime，睡眠期间不走。醒来后，wakeEpoch 可能已经是过去的时间，但还没触发；新的重试时间必然比它晚，于是被忽略。

模拟结果：14:00 预算用完，唤醒排在零点；15:00 睡眠，次日 08:00 醒来。第一次尝试失败，应在 08:01 重试，实际到 17:00 才重试。

要求：每轮开始或排定唤醒时，如果 wakeEpoch <= now()，就视为已过期，作废并重新排定。
测试：用假时钟重现上述场景，并确认旧定时器晚到时不会多跑一轮。

## 应改（本轮一起处理）

### 5. 保存设置会在主线程读写数据库

saveAll 在主线程调用 applySettings，后者会执行 resurrectFailedJobs()，换模型时还会从数据库读出全部向量。入库占着锁时界面会卡住。请移到后台串行执行，保证连续保存时最后一次生效。

### 6. 重试没有排除重复任务

旧版本会给同一文档留下多行 failed。resurrectFailedJobs 会把它们全部变成待处理，retryFailedJob 也不检查该文档是否已有未完成的任务，同一文档会被重复处理。
要求：每个文档最多复活一行，已有未完成任务时不复活。测试用两行旧 failed 记录开始。

### 7. 失败的重试仍会刷新列表

moved 把 failed 也算进去了，所以每次定时重试失败仍会触发刷新。搜索状态下会重跑查询，已经「加载更多」的结果会缩回第一页。
要求：列表内容只在 processed > 0 时刷新；只有失败时，更新计数和「失败」分区即可。搜索刷新也保留已加载的页数。
现有测试只检查了查询文字没变，没有检查结果页数。

### 8. 文档里可能记错嵌入模型

IndexerService.process 写 frontmatter 时又调用了一次 gateway.provider("embedding").model。中途换模型时，向量用的是旧模型，文件里却写成新模型。请在流程开头取一次嵌入配置，全程使用；embedConfigured 也从同一份配置判断。

## 小问题

- enqueueJob 仍吞掉写入错误。磁盘写满时，新文件不会入队，也没有提示和延迟重试。
- 嵌入缓存重建时，只移走了主文件，没有处理 -wal 和 -shm；也没有对应的测试。
- 任何打开错误都会被当成损坏。权限不足或被占用时不应移走文件，请只在确认是损坏时重建。

## 交回时

在 docs/handoff/s1.md 追加「第 2 轮 review 回应」，写明提交号、修复前的失败信息和修复后的结果。追加提交，推送后停下。

以上通过后，S1 就可以合并。