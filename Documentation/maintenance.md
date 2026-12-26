# 从日志长度决定何时整理

## 先读报告

维护报告以一次捕获的逻辑时间为基准，已过期、尚未写 tombstone 的记录单列。默认策略要求可减少至少 1 MiB 且占现有日志至少 30%，或者文件段数达到 16。两个空间条件同时满足才给出 reclaimableSpace。段数条件独立给出 segmentCount，用于控制打开时的描述符压力。显式配置的段数门槛允许 3 到 8191，避免干净的 checkpoint 加活动段组合反复触发。

```swift
let report = try store.maintenanceReport()
print(report.visibleKeys, report.expiredKeys, report.reclaimableBytes)
if let finished = try await store.compactIfNeededInBackground() {
    print(finished.checkpointBytes, finished.cleanupFailures)
}
```

`maintenanceReport` 不写文件。展示报告与实际操作之间业务可能继续写入，条件整理会在取得写入资格后重新计算。没有收益且段数未触线时返回 nil，没有轮转、提交或刷盘。`compact`、`compactReporting`、`compactInBackground` 则明确要求整理。库不会在每次 put 时隐式启动维护。

## 如何算出 135,662 字节

示例“维护”页有独立的缓存目录。先写 128 个章节，共 6 版，每份 1,024 字节。最后追加一份早已过期的 4,096 字节草稿。示例策略针对这组较小的样本改成 64 KiB、25% 和 8 段。可见键保持 128 条，过期条目为 1。当前日志合计 818,006 字节。

| 成本 | 字节 |
|---|---:|
| checkpoint 文件头 + 新活动段文件头 | 48 |
| 一帧的 28 字节头与 16 字节提交尾 | 44 |
| 128 条记录的固定字段，每条 25 字节 | 3,200 |
| `chapter-0` 到 `chapter-127` 的 UTF-8 键名 | 1,298 |
| 128 份最新内容 | 131,072 |
| 合计 | **135,662** |

本例没有并发增量。发布后与预估一致，少了 682,344 个日志字节。旧段退役前两套日志短暂并存，合计 953,668 字节。这个数字不包括清单、临时文件、备份、其他孤儿或更早快照仍持有的空间。APFS 的实际分配量和回收时机另行观察。

每帧有 4,096 操作和 16 MiB 正文两个限制。全部记录不超过 4,096 字节时，任意 4,096 条都可装下。或者所有正文合起来不超过 16 MiB，也可直接按操作数计算帧数。只有其他情况需要按键名排序，依照重写器的实际边界分帧。大小计算不读取 value。只读命令面对磁盘上一个尚未打开的库时，仍要扫描校验日志并重建索引。

## 并发发布

1. 取得写者资格后，按一次 TTL 截止时间留住有效索引与目录租约，轮转增量段。未过期的旧快照继续持有原文件引用。
2. 构建阶段无需持有写者锁。并发写入完成提交后，将触及的 key 加进集合。多次更新只保留一个 key。
3. 发布前等待写者资格，按变更集合把当前值的位置覆盖到 checkpoint 索引。已删除的 key 用 nil 移除。整个构建、同步和清单持久化期间，读者仍能使用旧的完整索引。
4. 清单替换成功后，在索引锁内交换两张字典，更新统计。旧索引释放和文件清理移到锁外。清理失败保留报告，按当前清单决定恢复。若发布结果不确定，先标记 requiresReopen 再释放写者，阻止后续提交。
5. 取消只在进入清单发布前生效。已轮转时会留下一份有效增量日志。`close()` 可以使随后发布返回 closed，任务仍持有租约直到收尾结束。进度回调在锁外，注入时钟和故障回调不可重入。

捕获、排序和重写仍需处理全部活跃记录。发布覆盖与变更 key 数相关。若几乎所有 key 都在构建期间变化，增量集合和新旧字典的内存成本会上升。旧快照长时间不释放时，删除旧路径也不能立刻释放磁盘块。

## 文件身份与失败状态

| 发生变化的文件 | 本次处理 | 接下来 |
|---|---|---|
| 未发布的 checkpoint | 发布前发现路径被替换，拒绝切换，保留替代文件 | 当前清单仍有效，可继续写入 |
| 增量段 | 替代文件已经影响当前恢复入口，终止发布 | 后续读写返回 requiresReopen，保留证据并确认原段后再打开 |
| 清理中的旧段 | 仅在路径和持有的描述符仍指向同一个普通文件时 unlink | 同名目录、同名不同文件都会保留，检查 cleanupFailures |
| 清单切换时发生 I/O 错误 | 当前实例标为 requiresReopen | 关闭并重新加载磁盘上通过校验的清单，再决定是否重试 |

应用必须独占受信任的目录。身份检查与 unlink 是两个系统调用，无法防止其他进程在两者之间主动替换路径。不要并发搬迁文件。手工执行 vacuumOrphans 前，先检查异常目录和备份，名称符合库规则且未被当前清单引用的普通文件会被视作孤儿。

## 命令行

```sh
swift run strata-tool maintenance /path/to/stopped-store
swift run -c release strata-tool maintenance-benchmark /tmp/strata-new-trial
```

第一条只读命令不新建锁、不修剪尾部，面对未迁移 v1 或截断日志会报错。检查时请停止写入。第二条要求一个不存在的目录，构造自己的样本，校验重开和并发写入结果。触发整理前确认有足够空间，避免把预期减少值当成操作所需空间。参考 [Apple 减少磁盘写入](https://developer.apple.com/documentation/xcode/reducing-disk-writes)。

清单随 Swift Package 资源打包。分发前根据实际集成方式复核 [Apple 的用途说明](https://developer.apple.com/documentation/bundleresources/app-privacy-configuration/nsprivacyaccessedapitypes/nsprivacyaccessedapitypereasons)。示例没有上传逻辑。 `C617.1` 覆盖应用自有目录的元数据访问。
