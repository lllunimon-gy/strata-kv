# 验证范围

在 Windows 上编辑，通过 GitHub 的 macOS runner 使用 Apple SDK 验证。完整证据见 [CI](https://github.com/lllunimon-gy/strata-kv/actions/workflows/ci.yml)。

| 阶段 | 已确认结果 |
|---|---|
| v0.2，ae680dc | 18 项测试、6 个子进程中断场景、iOS Simulator 编译、Release 基准 |
| v0.3，95b4212 | 30 项测试、8 个子进程中断场景、iOS Simulator 编译 |
| v0.4 核心，1a035f8 | 44 项测试、原中断矩阵、iOS Simulator 编译、Release 基准 |
| v0.4 最终扩展，27f09dd | 46 项测试、12 个子进程场景、阅读示例 iOS Simulator 编译、SQLite 基准通过；15 项引擎测试在 Thread Sanitizer 下通过 |

核心测试覆盖：批次截断每个字节、完整头/正文损坏、严格恢复与证据备份、随机模型对照、CAS 竞争、TTL/迁移、分段序列、封存段损坏、压缩并发删除、快照引用、取消与关闭、合批背压与失败完成。

CI 只是当前构建与运行的证据。没有在每个支持的最低系统版本上运行，也没有执行 iOS 真机、磁盘耗尽、系统挂起、文件保护和断电实验。
Thread Sanitizer 不能证明没有所有可能的竞争；进程退出实验不能替代电源丢失。
性能数字均来自原始输出，保存于 Benchmarks/Results；方法与限制见 Benchmarks/README.md。

v0.4 代码验证：[CI 运行](https://github.com/lllunimon-gy/strata-kv/actions/runs/38915457127)。后续文档/原始结果归档不改变该次验证的源码。

## v0.4.1 性能复查

最终实现 `4ad47954d3d8c6b9fff8f7fcd822b7f7582cfa0d`：[CI](https://github.com/lllunimon-gy/strata-kv/actions/runs/38921488308)。52 项单元/边界测试、12 个进程中断场景、iOS Simulator 示例编译及 15 项引擎 Thread Sanitizer 测试通过。
库和 CLI 源码与第一轮已测候选 13d32d7 相同；读取拆分试验未采用，增加的时钟语义测试保留。
两轮完整同机交替测量、未改善项、保留/回退决定见 [性能回退复查](../Benchmarks/regression-analysis.md)。
常规 CI 保留标准基准；六轮历史版本对照通过手动 Run workflow 执行，避免文档改动重复触发昂贵实验。


## 0.5 维护与联调

[8831d9a](https://github.com/lllunimon-gy/strata-kv/actions/runs/51915554044) 在静态检查之外实际启动两次 iOS 示例，检查生成数据、整理、全部章节和再次跳过。已编译两个外部调用方示例，并逐字节核对只读检查对完整、截断和损坏日志无改动。

[d167c58](https://github.com/lllunimon-gy/strata-kv/actions/runs/51917265566) 完成 68 项 Swift 测试、12 个进程中断场景、23 项引擎线程检查、Release 构建、两次启动和五库联调。线程检查是同一测试集的子集。新增四项覆盖目录、等长文件、待发布 checkpoint 和活动增量段的路径替换。原始基准、等待和同步阶段见[维护性能记录](../Benchmarks/maintenance-results.md)。

[1156929](https://github.com/lllunimon-gy/strata-kv/actions/runs/51918534317) 新增固定任务量的并发对照和两次应用启动时的安装包检查。[逐轮结果](../Benchmarks/Results/v0.5-fixed-traffic.json) 保留所有样本，包括写 P99 升高的轮次。下方提供的本地源码联调命令在此提交之后加入。

[1ba3f45](https://github.com/lllunimon-gy/strata-kv/actions/runs/51921277183) 的 73 项测试、12 个进程中断场景、27 项引擎线程检查和 iOS 模拟器两次启动均通过。新增测试覆盖清单断链、活动段被替换或硬链接、备份目标断链和存在其他分段时拒绝旧版迁移。联调分别从固定提交和本地目录构建，使用独立的构建目录，打印结果一致。

[4f698bd 的基准任务](https://github.com/lllunimon-gy/strata-kv/actions/runs/51922758393) 增加 3 项 Python 统计测试，验证 ABBA / BAAB 排列、A/A 对照、等速漂移和不完整样本拒绝。12 个区组的原始数字、普通写入与固定并发实验见[实测分析](../Benchmarks/maintenance-results.md)。

容量边界另外覆盖 5 个场景。清单格式实际编码 8,192 个名称并拒绝第 8,193 个。四项引擎测试把内部段数上限设为 3，分别验证满载后继续追加和单次发布、两次取消后重开重试、占用最后一个位置后保留并发增量、发布前及清单替换后注入错误。测试不会尝试在设备上同时打开 8,192 个文件。

[五库示例](../Examples/OfflineStudy/README.md) 的一次运行里，地图命中后先清 131,072 字节的过期天气，再清 393,216 字节的手册。内容剩 524,288 字节，包含索引等文件的目录有 581,632 个逻辑字节。Pulse 的三个区间均已结束，Strata 整理后的日志合计 258 字节，严格重开后读取结果一致。目录总量随 SQLite 和系统环境变化。

```sh
swift test --enable-code-coverage
python3 Tools/check_readme.py
swift run --package-path Examples/OfflineStudy offline-study
# 若同级目录包含其余四个仓库，也可以直接使用本地源码
GY_LABS_ROOT="$PWD/.." swift run --package-path Examples/OfflineStudy --scratch-path .build/local-study offline-study
swift build --product strata-tool
python3 Scripts/maintenance_check.py
python3 Scripts/crash_matrix.py
swift test --scratch-path .build/tsan --sanitize=thread --filter EngineTests
xcodebuild -project Examples/StrataExample.xcodeproj -scheme StrataExample \
  -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath DerivedData CODE_SIGNING_ALLOWED=NO build
python3 Tools/simulator_smoke.py
```

模拟器脚本检查显示名称、图标和包的隐私清单，在本机创建专用模拟器，运行完成后移除。CI 使用托管机器的预置设备。两次启动共用一次安装，截图与数字结果在 `artifacts/` 目录。
