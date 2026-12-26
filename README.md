# Strata

[![CI](https://github.com/lllunimon-gy/strata-kv/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/lllunimon-gy/strata-kv/actions/workflows/ci.yml)　**gy** · Swift 5.9+ / Objective-C · iOS 15+ / macOS 12+ · MIT

一次写入何时可以返回成功？压缩时又来了一个删除，重启后会不会把旧值恢复出来？Strata 用 Swift 管理索引和提交边界，用 Objective-C / C 处理文件锁、读写、同步和 CRC32。

<img src="Documentation/maintenance.png" width="310" alt="Strata 示例的 iOS 模拟器运行截图">

## 开始实验

在 Mac 上克隆仓库，用 Xcode 打开 [示例工程](Examples/StrataExample.xcodeproj)，选择 iPhone 模拟器运行。示例直接依赖仓库根目录的 Swift Package。已有工程可以在 Xcode 的 Add Package Dependencies 中选择本地目录，勾选 `Strata` 产品。要固定版本，可使用仓库 URL 和经过验证的提交号。

```sh
git clone https://github.com/lllunimon-gy/strata-kv.git
cd strata-kv
swift test
open Examples/StrataExample.xcodeproj
```

“维护”页有独立实验库。写入 6 版章节，对照整理建议和实际日志长度。再点一次按策略整理，检查是否跳过。切到“离线阅读”可保存阅读进度、迁移旧模型、制造版本冲突、观察草稿过期、合批写书签、创建并验证临时备份。文件操作放在后台，阅读库不会被维护页的样本替换。

[维护策略与 135,662 字节的来历](Documentation/maintenance.md) · [性能实验](Benchmarks/README.md) · [并发回退复查](Benchmarks/maintenance-results.md)

### 把五个库放进一次离线清理

在 Mac 上执行 `swift run --package-path Examples/OfflineStudy offline-study`。这个[独立命令行示例](Examples/OfflineStudy/README.md)读取 Folio 的容量偏好，按 Harbor 的 TTL 和访问顺序清理，用 Contour 复核内容文件，Pulse 记录阶段，再把结果写入 Strata，压缩后重开核对。首次构建会取得四个固定提交，iOS 示例和库本身不增加这些依赖。

## 已实现

| 范围 | 能力 | 对应入口 |
|---|---|---|
| 恢复 | 批次原子提交、头部/正文/提交尾 CRC、流式扫描、显式旧格式迁移 | `JournalCodec`、`Inspection` |
| 业务 | 命名空间、Codable 与 schema 迁移、TTL、CAS、快照分页 | `Operations`、`CodableStore`、`Snapshot` |
| 磁盘 | 日志分段、带校验的文件清单、按收益整理、后台压缩、孤儿文件清理 | `Manifest`、`Maintenance`、`Compaction` |
| 并发 | 单写者、多读者、自动合批、有界队列、压缩期间继续写入 | `KVStore`、`GroupedWriter` |
| 运维 | 只读检查、严格验证、备份后修复、备份与新目录恢复 | `strata-tool`、`Backup` |
| 实验 | 故障注入、子进程退出、线程竞争检查、Release 基准、SQLite 对照 | `Tests`、`Scripts`、`Benchmarks` |

## 从业务代码接入

```swift
import Foundation
import Strata

func savePosition(in url: URL) async throws {
    let store = try KVStore(directory: url, recovery: .strict)
    defer { store.close() }
    let reader = try store.namespace("reader")
    let old = try reader.entry("position")
    let result = try reader.compareExchange(
        "position", expectedRevision: old?.revision, value: Data("chapter-4".utf8)
    )
    if case .conflict = result { return } // 由业务决定重读或提示用户
    let page = try reader.snapshot().page(limit: 20)
    print(page.entries.count)
    let plan = try store.maintenanceReport()
    if plan.shouldCompact {
        let report = try await store.compactIfNeededInBackground()
        print(report?.checkpointBytes as Any)
    }
}
```

示例把常用接口集中在一起。实际项目应复用 store，在空闲时按需检查维护建议。同步 API 放到后台。高频更新可让多个已接纳请求共享一次提交。

```swift
import Foundation
import Strata

func saveBookmarks(in store: KVStore) async throws {
    let writer = try GroupedWriter(store: store, maximumDelay: 0.002)
    try await withThrowingTaskGroup(of: Void.self) { group in
        for n in 0..<100 {
            group.addTask { try await writer.writeBatch([.put("bookmark-\(n)", Data([1]))]) }
        }
        try await group.waitForAll()
    }
    try await writer.close() // 排空并同步，底层 store 由调用方持有
}
```

## 命令行与故障注入

```sh
swift build --product strata-tool
python3 Scripts/crash_matrix.py
python3 Scripts/maintenance_check.py
swift run strata-tool maintenance /path/to/stopped-store
swift run -c release strata-tool benchmark /tmp/strata-benchmark-new
```

基准目录必须不存在。maintenance 只检查停写后的库，不修复也不创建文件。重要数据请先备份。

## 存储边界

- 每个目录只能有一个写实例，不支持 App 与 Extension 多进程共享写入。
- key 最多 1024 UTF-8 字节，值最多 8 MiB，一个批次最多 16 MiB 正文、4096 次操作。
- 默认每段目标 4 MiB。一整个批次不会拆开，单段可以超过目标大小，一个文件清单最多 8,192 段。达到格式上限后追加到活动段，整理期间的新写入会收到 `compactionInProgress`。系统文件描述符可能更早耗尽，请按[段数策略](Documentation/maintenance.md)定期整理。
- `.synchronized` 在日志同步后确认，`.fullSync` 对相关日志和清单执行 `F_FULLFSYNC`，`.buffered` 需要显式 `flush`，`close` 不自动保证落盘。目录单独 `fsync`。这些调用不能代替实际断电实验。
- 写入返回错误时可能已经提交。普通写入/文件清单发布失败后关闭重开，再读取确认，不要把错误理解为“肯定没写进去”。压缩在发布前取消则保留可用实例。
- 快照固定索引和 TTL 判定时间，保留文件描述符，长时间持有快照会延迟旧文件真正释放空间。
- 默认恢复策略只修剪经过验证的不完整活动段尾部。重要数据可选 `.strict`，先 `verify` 再显式 `repair`。完整帧损坏不会自动丢弃。
- v1 必须显式迁移。v0.4 会自动接管单文件 v2，升级后的目录不能交给旧版本写入，也不支持直接降级。无加密功能。

## 阅读顺序

1. [设计与并发边界](Documentation/design.md)：先掌握提交点、文件所有权和压缩发布。
2. [磁盘格式](Documentation/format.md)：对照十六进制文件理解校验顺序。
3. [业务 API](Documentation/business-api.md)：练习模型升级、过期和版本冲突。
4. [实验手册](Documentation/experiments.md)：复现中断、取消、快照保留和备份恢复。
5. [性能说明](Benchmarks/README.md)：看原始结果、同步次数和比较条件。
6. [验证范围](Documentation/validation.md) · [迭代记录](Documentation/roadmap.md) · [变更记录](CHANGELOG.md)。

v0.4.1 的改动和同机六轮结果见 [性能回退复查](Benchmarks/regression-analysis.md)。原始数据包含未改善项，历史基线仍保留。
