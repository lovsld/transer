# S2 review 意见（第 1 轮）

- 审查对象：`stage/s2-engine` @ `dbeb7db`，差异范围 `bb6185f..dbeb7db`
- 结论：**暂不通过。** 主体做对了；有一条会让整个队列失败的路径，以及测试写进了用户的真实目录。

## 独立验证

| 项目 | 结果 |
|---|---|
| `./scripts/test_all.sh` | `TEST_ALL OK`（swift 76/76，engine 18） |
| 新 Swift 测试连跑 40 次 / 引擎测试连跑 40 次 | 0 失败 |
| 放回 9 个旧缺陷 | 每个都有测试变红 |
| TSan | 本轮审查没有重跑 |

## 必改

### 1. 引擎已退出、退出通知还没处理时，整个等待队列一起失败

位置：`Queue.dispatch` 的 catch → `retryOrFail` → `pump()`

此时 `supervisor.phase` 仍是 `.running`。写入抛 EPIPE，任务记一次崩溃重试并回到 `.waiting`，`pump()` 立刻再发同一个任务，再失败，标记失败；接着下一个。同步把队列走完。实测拖入 5 个文件，5 个全部 `.failure("engine send failed…")`，引擎重启后也不恢复，3 次都一样。

两种触发：
- 引擎空闲时被杀或自己退出，用户紧接着拖入。
- 引擎回完结果就退出，而主线程正忙着写结果（测试里延迟 0.5 秒必现；不加延迟 20 次没出现）。

要求：写入失败且引擎已经不在时，任务保持 `.waiting`，不记崩溃重试，不再继续 `pump()`，等退出回调走监督器重启后续发。引擎还活着却写不进去，才按任务失败处理。
测试：`testDropOntoDeadEngineKeepsTheQueue`、`testSlowWriterThenEngineExitKeepsTheQueue`。

### 2. 测试写进了用户的真实目录

`QueueTests` 用默认的 `Queue()`，没有设 `resultWriter`，结果写进 `~/NotchDropOut`；引擎日志写进 `~/Library/Logs/NotchDrop/engine.log`。实测该目录里有 593 个 `ok-N` 假结果（02:51–03:36），交接文件写的「全部用临时目录」不成立。评审方跑 `test_all.sh` 时也因此写入过一次。

要求：测试里的输出和日志都指向临时目录（`Queue` 支持注入 `EngineClient` 或日志路径）；加一条断言结果路径在临时目录内；更正 `s2.md`。**不要删除已经写进去的文件**，由用户决定。
改完验证：跑 `test_all.sh` 前后，`~/NotchDropOut` 文件数和 `engine.log` 行数不变。

## 应改

3. **取消后遇到崩溃，任务被重跑到成功。** `engineCrashed` 不看任务是否已请求取消。实测 `state=success`，同一任务发了两次。要求：记下取消请求，崩溃或发送失败时直接落到 `.cancelled`。测试：`testCancelThenCrashStaysCancelled`。
4. **取消的任务不算结束。** `Task.finished` 漏了 `.cancelled`：队列清空后 `completed=1/2`、`progress=0.5`。测试：`testCancelledCountsAsFinished`。
5. **「先读完输出，再判定崩溃」没有实现**（PLAN 第 3 节）。`stdoutDrained` 和 `exited` 只写不读，退出回调直接触发崩溃处理。实测结果晚到时，成功的任务 `crashRetries=1`。要求：进程退出且 stdout 读到 EOF 后才回调，设一个超时兜底；测试覆盖「回大结果后立刻退出」。
6. **写结果和读设置仍在主线程**（PLAN 第 3 节要求移到后台），交接里没有提。它还放大了必改 1 的时间窗口。移到后台、结果回主线程；如果不做，写明理由。

## 小问题

- `PROTOCOL.md` 写 `usage` 每个能力一条，实际每次模型调用一条。
- `server._convert` 对未知类型提前返回，主循环登记的取消标志没有移除。
- `stopAndWait` 的 SIGKILL 前先确认进程仍在运行。

## 交回里问的两件事

- `willTerminateNotification` 的 observer 不用移除。
- `progress` 丢弃、监督器不记「哪个文件一直崩」、没有 `id` 的行被丢弃：记进交接文件的「范围外」即可，不进 S3。S3 只做数据正确性。

## 交回时

在 `docs/handoff/s2.md` 追加「第 1 轮 review 回应」，把本文存为 `docs/handoff/s2-review-1.md`，参考测试放进 `Tests/NotchDropTests/`。追加提交，推送后停下。
