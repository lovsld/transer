# S2 review 意见（第 3 轮）

- 审查对象：`stage/s2-engine` @ `683d044`，差异范围 `5bee3bf..683d044`
- 结论：**通过。** 用户确认合并。

## 独立验证

| 项目 | 结果 |
|---|---|
| `./scripts/test_all.sh` | `TEST_ALL OK`（Swift 84/84） |
| 慢写结果时引擎退出（第 2 轮复现） | 每个文件只发送一次 |
| 引擎被杀后立刻拖入 5 个文件，60 轮 | 0 失败 |
| TSan `concurrencytest` | 0 告警 |
| TSan `swift test` 3 次 | `EngineClient.swift`、`Queue.swift` 均 0 条 |
| 真实引擎转换 txt / md / csv / 不存在的文件 | 前三个成功，最后一个报错 |
| 测试是否写真实目录 | 否 |

## 合并时补的测试

`testUnsentTaskIsNotChargedACrashRetry` 放闸太早，去掉派发序号判断仍然通过。改为等重启后的派发排上再放闸。

## 遗留（不阻塞）

- convert 写进了正在退出的引擎的管道、引擎没读到，仍会记一次崩溃重试。
- 引擎在真实转换途中退出时的排空行为只用假引擎测过。
- 取消功能已接通，界面上还没有取消按钮。
