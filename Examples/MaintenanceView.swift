import SwiftUI
import Strata

private struct Study {
    enum Action { case inspect, seed, maintain }
    struct Result {
        let before: MaintenanceReport
        let current: MaintenanceReport
        let publication: CompactionReport?
        let verified: Int
        let skipped: Bool
    }

    let root: URL
    private var policy: MaintenancePolicy {
        MaintenancePolicy(minimumReclaimableBytes: 64 * 1024, minimumReclaimableRatio: 0.25, segmentThreshold: 8)
    }

    private func key(_ n: Int) -> String { "chapter-\(n)" }
    private func payload(_ n: Int, _ revision: Int) -> Data {
        Data(repeating: UInt8((n + revision) % 256), count: 1024)
    }

    func run(_ action: Action) async throws -> Result {
        let store = try KVStore(directory: root, segmentBytes: 192 * 1024)
        defer { store.close() }
        if action == .seed {
            for rev in 0..<6 {
                try store.writeBatch((0..<128).map { .put(key($0), payload($0, rev)) })
            }
            try store.writeBatch([.put("expired-draft", Data(repeating: 1, count: 4096),
                                     expiresAt: Date(timeIntervalSince1970: 1))])
        }
        let before = try store.maintenanceReport(policy: policy)
        var publication: CompactionReport?
        var skipped = false
        if action == .maintain {
            publication = try await store.compactIfNeededInBackground(policy: policy)
            let unchanged = try store.statistics().logBytes
            let again = try await store.compactIfNeededInBackground(policy: policy)
            let after = try store.statistics().logBytes
            skipped = again == nil && unchanged == after
        }
        let current = try store.maintenanceReport(policy: policy)
        var verified = 0
        if current.visibleKeys > 0 {
            for i in 0..<128 {
                if try store.get(key(i)) == payload(i, 5) { verified += 1 }
            }
        }
        return Result(before: before, current: current, publication: publication,
                      verified: verified, skipped: skipped)
    }
}

@MainActor
struct MaintenanceView: View {
    @State private var result: Study.Result?
    @State private var busy = false
    @State private var message: String?
    private let stage = ProcessInfo.processInfo.environment["STRATA_SMOKE"]
    private var root: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(stage == nil ? "StrataStudy" : "StrataSmoke")
    }

    var body: some View {
        List {
            if let data = result {
                overview(data.current)
                if let report = data.publication, let metrics = report.metrics {
                    Section {
                        row("整理前", bytes(metrics.logBytesBefore))
                        row("发布后", bytes(metrics.logBytesAtPublication))
                        row("两套日志并存", bytes(metrics.overlappingLogBytes))
                        row("构建", milliseconds(metrics.buildNanoseconds))
                        row("发布", milliseconds(metrics.publishNanoseconds))
                        row("退役日志", "\(report.retiredSegments) 段")
                        row("再次检查", data.skipped ? "已跳过" : "仍需整理")
                    } header: { Text("本次整理") }
                }
                Section {
                    row("可见记录", "\(data.current.visibleKeys) 条")
                    row("已过期", "\(data.current.expiredKeys) 条")
                    row("有效值长度", bytes(data.current.visibleValueBytes))
                    row("整理后预计", bytes(data.current.projectedLogBytes))
                    if data.current.visibleKeys > 0 {
                        row("内容核对", "\(data.verified) / 128")
                    }
                } header: { Text("空间明细") }
                footer: {
                    Text("按编码后的日志长度估算。清单、备份、旧快照和文件系统分配量另计。")
                }
            }
            if let message { Text(message).foregroundColor(.secondary) }
            Section {
                Button { run(.seed) } label: {
                    Label("写入 6 版章节", systemImage: "square.stack.3d.up")
                }.disabled(result?.current.shouldCompact == true)
                Button { run(.maintain) } label: {
                    Label("按策略整理", systemImage: "arrow.down.right.and.arrow.up.left")
                }
                Button("重新检查", action: { run(.inspect) })
            } header: { Text("独立实验库") }
            footer: {
                Text("128 个章节反复写入 6 版，附一条过期草稿。达到 64 KiB 且占比至少 25%，或日志达到 8 段时整理。")
            }
        }
        .disabled(busy)
        .navigationTitle("日志维护")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if busy { ProgressView() } else { Text("Strata").font(.headline).foregroundColor(.indigo) }
            }
        }
        .onAppear {
            guard result == nil && !busy else { return }
            run(stage == "seed" ? .seed : stage == "reopen" ? .maintain : .inspect)
        }
    }

    private func overview(_ report: MaintenanceReport) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 15) {
                HStack {
                    Label(report.shouldCompact ? "建议整理" : "暂时无需整理",
                          systemImage: report.shouldCompact ? "square.stack.3d.up" : "checkmark.circle")
                        .font(.headline).foregroundColor(report.shouldCompact ? .indigo : .green)
                    Spacer()
                    Text("\(report.segments) 段").foregroundColor(.secondary)
                }
                Text(bytes(report.logBytes)).font(.system(.largeTitle, design: .rounded).bold())
                ProgressView(value: 1 - report.reclaimableRatio).tint(.indigo)
                HStack {
                    Text("预计可减少 \(bytes(report.reclaimableBytes))")
                    Spacer()
                    Text(String(format: "%.1f%%", report.reclaimableRatio * 100))
                }.font(.subheadline).foregroundColor(.secondary)
            }.padding(.vertical, 8)
        } footer: { Text("色条表示整理后仍需保留的日志比例。") }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack { Text(label); Spacer(); Text(value).monospacedDigit().foregroundColor(.secondary) }
    }
    private func bytes(_ n: Int64) -> String {
        n < 1024 ? "\(n) B" : String(format: "%.1f KiB", Double(n) / 1024)
    }
    private func milliseconds(_ n: UInt64) -> String { String(format: "%.2f ms", Double(n) / 1_000_000) }

    private func run(_ action: Study.Action) {
        guard !busy else { return }
        busy = true
        message = nil
        let job = Study(root: root)
        Task {
            defer { busy = false }
            do {
                let data = try await Task.detached(priority: .userInitiated) { try await job.run(action) }.value
                result = data
                if action == .maintain && data.publication == nil { message = "本次检查已跳过，没有轮转日志。" }
                if let stage { try record(stage, data) }
            } catch { message = "维护失败，\(error)" }
        }
    }

    private func record(_ stage: String, _ data: Study.Result) throws {
        #if targetEnvironment(simulator)
        let report: [String: Any] = [
            "stage": stage, "seeded": data.verified == 128, "visible": data.current.visibleKeys,
            "expired": data.current.expiredKeys, "logBytes": data.current.logBytes,
            "projected": data.current.projectedLogBytes, "saving": data.current.reclaimableBytes,
            "verified": data.verified, "performed": data.publication != nil, "skipped": data.skipped,
            "segments": data.current.segments
        ]
        let file = root.deletingLastPathComponent().appendingPathComponent("strata-\(stage).json")
        try JSONSerialization.data(withJSONObject: report).write(to: file, options: .atomic)
        #endif
    }
}
