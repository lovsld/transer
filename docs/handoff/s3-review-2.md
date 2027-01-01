# S3 review 意见（第 2 轮）

- 审查对象：`stage/s3-data` @ `d40c96a`，差异范围 `7bc65b7..d40c96a`
- 结论：**暂不通过。** 第 1 轮的 6 项方向都对，还有 3 个缺口和 1 个应改项。改动都很小。

## 独立验证

| 项目 | 结果 |
|---|---|
| `./scripts/test_all.sh` | `TEST_ALL OK`（121/121） |
| 第 1 轮参考测试 | 原样，5 条通过 |
| S3 测试连跑 10 次 | 0 失败 |
| TSan | `concurrencytest` 0 条；`swift test` 56 条，不涉及 `KnowledgeBaseModel` 的 2 条在旧测试里 |
| 真实目录 | 没有变化 |
| 参考测试 `S3Round2Tests.swift` | 3 条全部失败 |

## 按顺序做，一次一项

### 必改 1：库被移走后，拖入一个文件就把原路径建回来了

装配失败后走 `NotchController` 的离线写入，`writeNew` → `ensureOneDir(inbox)` 连根目录一起创建。下次启动就当成只是缺子目录，打开一个空库。
要求：根目录记录过且不存在时，任何写入都不能创建它。建议放在 `ensureOneDir` 里判断并抛错；这时转换结果写到 `~/NotchDropOut`（`Output.write`），不能丢。
测试：`testDropAfterMoveDoesNotRecreateTheLibrary`。另加一条断言转换结果落在了输出目录。

### 必改 2：“永不清理”期间也记了启用时间

`runTrashPass` 无论天数多少都调 `ensureCleanActivated`。用户设 0 用了两个月再改成 30，旧文件立即删除。另外 `setMeta` 用 `try?`，写失败时按 `.distantPast` 处理，同样立即删。
要求：天数大于 0 时才记；改成 0 时清掉记录；记不下来或读不出来就不删。
测试：`testDisabledRetentionDoesNotStartTheWindow`，另加“记录写不进去时不删”。

### 必改 3：设置文件损坏时点“保存”，原文件被默认值覆盖

设置窗口是 `load()`（拿到默认值）再 `save()`。覆盖后状态变回正常，自动清理按 30 天恢复。
要求：`save` 发现现有文件损坏时，先复制一份备份（文件名带时间），再写。
测试：`testSavingOverACorruptSettingsFileKeepsACopy`。

### 应改 4：在 Finder 删掉整个月份文件夹后，重投的文件永远不入库

实测：`docs=1`、新任务一直 `pending`、搜索仍返回指向不存在文件的旧结果。原因是父目录缺失一律算“读不到”。
要求：知识库根目录和 `library/` 都可读时，它下面缺失的子文件夹按“已删除”处理。根目录或 `library/` 本身缺失、读不了，仍按“读不到”。两种情况都写测试。

## 交回时

本文存为 `docs/handoff/s3-review-2.md`，参考测试放进 `Tests/NotchDropTests/`，在 `s3.md` 追加“第 2 轮 review 回应”。参考测试只在假主目录跑。追加提交，推送后停下。
