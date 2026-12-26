# 性能实验

作者 gy。原始统计和环境保存在 `Results/`，CI 链接与解读见对应的实验记录。

```sh
swift run -c release strata-tool benchmark /tmp/strata-benchmark-new > benchmark.json
```

## 负载定义

| 名称 | 调用次数 × 批次 | 值大小 | 同步模式 |
|---|---|---|---|
| single-sync-write | 200 × 1 | 256 B | synchronized |
| batch-sync-write | 200 × 10 | 256 B | synchronized |
| random-read-warm-cache | 2000 次读取 | 256 B | OS 热缓存 |
| same-key-overwrite | 2000 × 1，反复覆盖同 key | 256 B | buffered，末尾 flush |
| reopen-warm-cache | 同目录重开 10 次 | 1 个活跃 key、2000 帧历史 | 热缓存 |
| compact-overwritten-log | 1 次压缩 | 上一项日志 | synchronized |
| sync-write-4096/65536-bytes | 各 200 × 1 | 4 KiB / 64 KiB | synchronized，含必要轮转 |
| automatic-group-sync-write | 200 轮，每轮 10 个独立请求 | 256 B | synchronized |
| SQLite 对照 | 分别 200 × 1、200 × 10 | 256 B | WAL + FULL，fullfsync=OFF |

自动合批计时从该轮第一个请求提交开始，到该轮全部回调结束，包含验证、排队和提交；P50/P95/P99 是每轮延迟。
基准参数是每组最多 10 个请求、最大等待窗口 10 ms，每轮立即提交满 10 条；尚未覆盖低流量下等待窗口对延迟的影响。库默认是最多 64 条、2 ms 窗口。
手动 batch 同样按整个批次计时。不要把“200 个批次”和“200 个 key”当成相同工作量。

SQLite 使用 Apple SDK 自带库、预编译 statement、WITHOUT ROWID 表，每批显式事务，关闭自动 WAL checkpoint。
Strata synchronized 对应 fsync 路径，SQLite 关闭 Apple fullfsync；二者的数据结构、缓存和元数据 IO 仍不同。
SQLite 字节数在连接关闭/最终 checkpoint 前统计，包含 db/WAL/SHM；Strata logBytes 只统计清单引用的日志，不含 manifest、备份、孤儿文件及被快照保留但已 unlink 的文件，不能直接当成全目录占用比较。
SQLite 不是 Strata 库的运行依赖，只有基准命令链接它。

## 如何解释数据

`syncCount` 是本实例发起的日志同步次数，包括头初始化、轮转、压缩和 flush，不统计 manifest 与目录同步；不能称为系统全部 fsync 次数。
`recoveryBufferBytes` 是恢复时最大单次读取，不是总内存。索引、临时解码、CoW 和快照仍有内存成本。
`processPeakResidentBytes` 是整个基准进程的峰值，包含所有前序负载及 SQLite，无法归因到某一个测试。
P99 用排序后的样本索引估算；200 次只适合发现明显变化，10 次 reopen 的高分位尤其不稳定。

v0.2 与 v0.4 使用不同次共享 CI 运行，不是受控同机 A/B。表中相同负载可观察量级，但不能仅凭一次下降声称固定百分比收益。
合批减少提交次数可由 frameCount/syncCount 验证；它也引入等待窗口。CRC 查表减少每字节位运算，不意味着整条写入链路同比加速。
压缩期间的并发正确性由确定性测试和线程检查器验证；真实业务下的读写尾延迟、空间峰值和能耗尚需真机负载记录。

当前不提供“比 SQLite 快”的统一结论。先检查负载是否与你的业务相似，再在同一设备、相同版本与相同持久性设置下重复实验。

[已记录的结果与对照表](results.md)。

## 同机复查

[v0.4.1 性能回退分析](regression-analysis.md) 使用同一探针对 v0.2、v0.4 和候选代码预热后交替测量六轮，并保留每轮数据。它与上面的单次历史基准用途不同。

```sh
python3 Benchmarks/compare.py --workspace /tmp/strata-compare-new --output comparison.json --rounds 6
```

需要 macOS、完整 Git 历史和一个不存在的工作目录。比较在独立克隆中构建，不改动当前 checkout。同步写测 1,000 批，缓冲写测 3,000 批；读取每轮 100,000 次，热重开 15 次，小规模压缩 10 次，大规模压缩 1 次。阶段回调只用于单独的剖分负载，不混入正常路径测量。

常规 push CI 运行正确性检查和标准基准。完整六轮对照在 Actions 的 CI 页面选择 Run workflow 手动运行，避免每次文档提交都重新构建三个历史版本。前两轮实验原始结果均已归档；读取拆分试验未被采用，见分析报告中的决策。

## 0.5 维护实验

[为什么先变慢，之后怎样复查](maintenance-results.md)。常规 CI 另运行下面三组对照。旧版固定为 b1fb143，每个工作目录必须事先不存在。手动的 v0.2 / v0.4 三版对照仍可用。

```sh
python3 Benchmarks/maintenance.py --workspace /tmp/strata-maintenance-new --output maintenance.json --fixed-output fixed.json
python3 Benchmarks/compare.py --previous --workspace /tmp/strata-previous-new --output previous.json --paired-output paired.json
python3 Benchmarks/write_phases.py --workspace /tmp/strata-phases-new --output phases.json
```

第一组用相同二进制运行两种场景。maintenance.json 覆盖捕获后到清理完成之间的请求。fixed.json 在捕获前确认读写双方均已开始，然后执行完 120,000 次读取和 1,500 次同步写入。两个场景都验证重开后的最终提交号与所有增量键。第二组比较普通路径。第三组只在临时克隆的普通写入路径中插入四次计时，每轮 1,000 次单条同步写入，验证每次同步、无轮转和实际提交数。它不会调用故障回调。第三组样本逐次扣除同步区间后才汇总，避免用两个分位数相减估算其他阶段。

新记录中的 `completionMicros` 从启动任务前开始，等整理和两个请求线程全部结束时停表。`workloadMicros` 还包含排序和计算分位数。两者都排除初始化与重开校验。较早的样本只有后一个字段，且可能在写入尚未完成时就对读取样本排序。比较前请核对 `sourceSHA256`，只在同一份探针的同一次运行内做成对比较。

### 同一版本和自己比较

`--paired-output` 复用 `--previous` 的两份 Release 二进制，每个进程只测一种单写负载。每种负载预热两版各一次。在一个区组内，四次连续运行按 A、B、B、A 排列，下个区组反过来。A 固定为 0.4.1。B 在 A/A 对照中是完全相同的旧版程序，在 A/B 对照中是本次候选。每种模式、每组对照都跑 12 个区组。同步单写每次 1,000 个请求，缓冲单写每次 3,000 个请求，256 字节。准备、检查同步次数、flush、严格重开与核对首尾值都不计时。

一个区组里，相同侧的两个进程分别求 P50 或 P99，再取两个值的均值。计算本组的 100 × (B / A − 1)，最后对 12 个变化率取中位数。先后次序的平均位置相同，能抵消区组内的等速漂移。相同版本的差异给出本次测量本身的波动尺度。它不能控制突发的磁盘延迟，也不能当作统计显著性检验。所有区组完整保留。可用 `python3 Benchmarks/test_paired_writes.py` 验证分组计算。

[相邻单写原始数据](Results/v0.5-single-paired.json)中的四个进程属于同一区组。合计 48 个区组、192 次计时进程，预热另外计算。分位数采用 [ComparisonProbe](ComparisonProbe.swift) 的 0 起算索引 floor((n − 1) × p)。这里的 n 等于 1,000 或 3,000，P50 和 P99 落在与向上取整的秩相同的位置。每版都用相同二进制先完成一轮常规实验序列，然后切换为每进程单一负载。
