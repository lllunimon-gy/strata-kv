# 一次离线清理，五种证据

**gy** · 独立 macOS 命令行示例 · [完整代码](Sources/OfflineStudy/Study.swift)

在 Strata 仓库根目录执行。需要 macOS 12+ 和 Swift 5.9+，首次构建需要联网取得其余四个公开仓库。示例使用本地 Strata 和 [Package.swift](Package.swift) 固定的四个提交。Strata 库及 iOS 示例不依赖这些包。

```sh
swift run --package-path Examples/OfflineStudy offline-study
```

如果已经取得这五个源码目录，在它们的共同父目录下执行以下命令即可离线构建。保留原目录名，不要求存在 .git。环境变量仅对本次命令生效。使用单独的构建目录，以免误用其他版本的依赖缓存。

```sh
GY_LABS_ROOT="$PWD" swift run --package-path strata-kv/Examples/OfflineStudy \
  --scratch-path strata-kv/Examples/OfflineStudy/.build/local offline-study
```

每次运行新建临时目录和独立偏好域。程序退出前移除本次样本。无需传入目录或真实数据。验证失败时命令返回非零状态。只打印汇总值，不输出文件路径、事件上下文或会话标识。

| 顺序 | 输入与动作 | 核对 |
|---|---|---|
| 1 · [Folio](https://github.com/lllunimon-gy/folio-preferences) | 在默认 768 KiB 的偏好上做条件写入，重读 512 KiB | 来源是 stored，值通过范围校验 |
| 2 · [Harbor](https://github.com/lllunimon-gy/harbor-cache) | 放入 512 KiB 地图、384 KiB 手册、128 KiB 天气。关闭后时间推进十秒，重开并读地图 | 天气先过期，手册因容量压力被淘汰。两次 trimStep 各只删除一项 |
| 3 · [Contour](https://github.com/lllunimon-gy/contour-disk) | 每次在关库后扫描 content。基线放在被测目录之外 | 从 1,048,576 降至 524,288 个逻辑字节，只少了两个文件。另扫整个目录观察数据库的开销 |
| 4 · [Pulse](https://github.com/lllunimon-gy/pulse-monitor/tree/feat/diagnostics-lab) | 给准备、清理和复查三个阶段分别创建 Span | 三段都结束，可用 Instruments 看 signpost。这里记录业务区间，没有在命令行模拟 UI 卡顿 |
| 5 · [Strata](../../README.md) | 在独立目录写入清理前后记录，按低阈值整理 | 日志估值与实测一致。严格重开后最新记录仍有 1 项、2 批、减少 524,288 字节 |

[一次 CI 记录](https://github.com/lllunimon-gy/strata-kv/actions/runs/51917265566) 中，清理后包含索引的目录有 581,632 个逻辑字节，比内容文件多 57,344 字节。这部分与 SQLite 文件状态和系统环境有关，代码只校验数值关系。整理后的 Strata 日志有 258 字节。

## 哪些变化应当让测试失败

把读取地图的一行换成读取手册。访问时间会让地图排在手册之前，原来的顺序断言将失败。把注入时钟从十秒改为一秒，天气仍有效，首个候选也会变化。一次只改一处，留意哪些检查依赖访问顺序，哪些依赖过期时间。

这里的预算只覆盖被索引内容的长度。SQLite 辅助文件和文件系统分配量单独观察。示例不依赖网络下载业务资源，成功运行也不说明已验证低空间、掉电或真机能耗。
