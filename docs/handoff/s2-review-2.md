# S2 review 意见（第 2 轮）

- 审查对象：`stage/s2-engine` @ `5bee3bf`，差异范围 `dbeb7db..5bee3bf`
- 结论：**暂不通过，剩 2 个必改项。** 第 1 轮的 6 项修复有效。

## 独立验证

| 项目 | 结果 |
|---|---|
| `swift test` / `./scripts/test_all.sh` | 82/82，`TEST_ALL OK` |
| S2 三个测试类连跑 20 次 | 0 失败 |
| 测试是否写真实目录 | 否。假主目录和真实目录都没有新增 |
| 引擎被杀后立刻拖入 5 个文件，60 轮 | 0 失败 |
| 去掉排空等待 | `testBigResultThenImmediateExitIsNotACrash` 5/5 变红 |
| TSan `concurrencytest` | 0 告警 |
| TSan `swift test` | 见必改 2 |

## 必改

### 1. 写结果慢时引擎退出，下一个文件被发送两次

位置：`Queue.dispatch` / `sendConvert` / `engineCrashed`。上一轮应改 6 引入。

派发准备和结果写入共用一个串行 `io` 队列，任务在真正发送之前就标成 `.processing`。复现：第 1 个结果写 2.5 秒；引擎回完第 2 个文件后退出；此时第 3 个任务已标 `.processing`，但 convert 还排在 `io` 队列里。`engineCrashed` 给它记一次崩溃重试、放回 `.waiting`，重启后再派发一次，最后两个 `sendConvert` 都发出去。

实测 3/3：`converts=1,2,3,3`，`f3` 的结果写了两次，任务 3 `retries=1`。`file` 模式会多出一个重复文件，`library` 模式多一篇重复文档。

同一根因的另一面：写 0.5 秒时，没有重复发送，但任务 2 没到过崩溃的引擎，也被记了一次重试，之后再崩一次就直接失败。

要求：
- 派发不排在结果写入后面。
- 每次派发带一个序号，`sendConvert` 只在任务仍是这次派发的 `.processing` 时发送。
- 只有 convert 已经发出的任务，引擎退出时才记崩溃重试。

测试（用慢 `resultWriter` 固定时序）：断言每个 id 只收到一次 convert、每个结果只写一次、没发出过的任务 `crashRetries == 0`。

### 2. `EngineClient` 仍有数据竞争，回应里的说法不对

回应写「`dbeb7db` 上告警点逐条对得上，本轮没有新增竞争」；第 1 版交接写 `EngineClient` 竞争「现在 0 条」。实测：

| 提交 | 告警总数 | 其中 `EngineClient.swift` |
|---|---|---|
| `dbeb7db` | 67 | 10 |
| `5bee3bf` | 73 | 17 |

单次条数会波动，但不是 0。涉及 `session`、`exited`、`stdoutDrained`、`stopped` 等字段：主线程在 `start()`/`stop()` 里写，三个回调线程同时读。这在正式版里同样发生，不是测试缝。

要求：这些状态用一把锁或一个串行队列保护。`terminationHandler` 等待排空时不能持锁，否则读取线程进不来。重跑 `swift test --sanitize=thread`，用下面的命令数出 `EngineClient.swift` 的告警，应为 0；更正交接里的两处说法，贴实际输出。

```
grep 'SUMMARY: ThreadSanitizer' <日志> | grep -c EngineClient.swift
```

## 交回时

本文存为 `docs/handoff/s2-review-2.md`，在 `s2.md` 追加「第 2 轮 review 回应」。追加提交，推送后停下。跑测试前设 `CFFIXED_USER_HOME` 到临时目录。
