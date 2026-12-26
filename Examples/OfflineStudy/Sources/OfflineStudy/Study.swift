import Foundation
import Folio
import Contour
import Harbor
import Pulse
import Strata

private struct Reading: Codable, Equatable {
    let contentBytes: Int64
    let items: Int
    let removedBytes: Int64
    let batches: Int
}

private enum StudyError: Error {
    case failed(String)
}

private func require(_ condition: Bool, _ message: String) throws {
    guard condition else { throw StudyError.failed(message) }
}

@main
struct OfflineStudy {
    static func main() async throws {
        let fm = FileManager.default
        let id = UUID().uuidString
        let root = fm.temporaryDirectory.appendingPathComponent("OfflineStudy-" + id, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let suite = "dev.gy.offline-study." + id
        guard let defaults = UserDefaults(suiteName: suite) else { throw StudyError.failed("Preferences suite") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = Preferences(defaults: defaults, namespace: "offline")
        let target = PreferenceKey<Int>("targetKiB", default: 768, validate: { (1...1_024).contains($0) })
        let original = try preferences.preview(target)
        try preferences.set(512, for: target, ifUnchanged: original)
        let choice = try preferences.read(target)
        try require(choice.origin == .stored, "Preference was not stored")
        let budget = Int64(choice.value) * 1_024

        let cacheRoot = root.appendingPathComponent("Cache", isDirectory: true)
        let blobs = cacheRoot.appendingPathComponent("content", isDirectory: true)
        let results = root.appendingPathComponent("Results", isDirectory: true)
        let baseline = Baseline(url: root.appendingPathComponent("before.json"))
        let spans = SpanRecorder()
        let map = Data(repeating: 1, count: 512 * 1_024)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let seedSpan = spans.begin("Seed offline map")
        let initial = try DiskCache(directory: cacheRoot, capacity: 2_097_152, now: { start })
        try await initial.put(map, forKey: "A-map")
        try await initial.put(Data(repeating: 2, count: 384 * 1_024), forKey: "B-guide")
        try await initial.put(Data(repeating: 3, count: 128 * 1_024), forKey: "C-weather", ttl: 5)
        let oldUsage = try await initial.usage()
        try await initial.close()
        spans.end(seedSpan)
        let scanner = DiskScanner()
        let before = try scanner.scan(root: blobs)
        try require(before.isComplete && before.logicalBytes == UInt64(oldUsage), "Initial content accounting")
        try baseline.save(before)

        // Advance only the injected clock. The weather now expires. Reading the map protects it from LRU.
        let trimSpan = spans.begin("Evict expired then oldest")
        let cache = try DiskCache(directory: cacheRoot, capacity: 2_097_152, now: { start.addingTimeInterval(10) })
        let hit = try await cache.get("A-map")
        try require(hit == map, "Map was lost across reopen")
        let preview = try await cache.previewTrim(to: budget, limit: 2)
        try require(preview.map(\.key) == ["C-weather", "B-guide"], "Eviction order")
        try require(preview.map(\.reason) == ["expired", "capacity"], "Eviction reasons")
        let first = try await cache.trimStep(to: budget, limit: 1)
        let second = try await cache.trimStep(to: budget, limit: 1)
        let remaining = try await cache.usage()
        let stats = await cache.statistics
        try await cache.close()
        spans.end(trimSpan)
        try require(first.hasMore && !second.hasMore && first.removedLogicalBytes == 131_072
                    && second.removedLogicalBytes == 393_216 && remaining == budget, "Batch progress")
        try require(first.fileDeletionFailures.isEmpty && second.fileDeletionFailures.isEmpty, "Unlink")
        let scanSpan = spans.begin("Check content against index")
        let after = try scanner.scan(root: blobs)
        let difference = try SnapshotDifference(before: baseline.load(for: blobs), after: after)
        let entireDirectory = try scanner.summarize(root: cacheRoot)
        spans.end(scanSpan)
        try require(difference.removed.count == 2 && difference.added.isEmpty && difference.changed.isEmpty,
                    "Unexpected disk changes")
        try require(after.logicalBytes == UInt64(remaining) && entireDirectory.isComplete
                    && entireDirectory.total.logicalBytes >= after.logicalBytes, "Content versus auxiliary files")

        let record = Reading(contentBytes: remaining, items: after.files.count, removedBytes: oldUsage - remaining,
                             batches: stats.committedDeletionBatches)
        let key = CodableKey<Reading>("last-cleanup")
        let store = try KVStore(directory: results, recovery: .strict)
        defer { store.close() }
        let journal = try store.namespace("offline")
        try journal.set(Reading(contentBytes: oldUsage, items: 3, removedBytes: 0, batches: 0), for: key)
        try journal.set(record, for: key)
        let policy = MaintenancePolicy(minimumReclaimableBytes: 1, minimumReclaimableRatio: 0)
        let plan = try store.maintenanceReport(policy: policy)
        let completed = try await store.compactIfNeededInBackground(policy: policy)
        try require(completed?.checkpointBytes == plan.estimatedCheckpointBytes, "Checkpoint estimate")
        let final = try store.statistics()
        try require(final.logBytes == plan.projectedLogBytes, "Published log sizes")
        store.close()
        let reopened = try KVStore(directory: results, recovery: .strict)
        defer { reopened.close() }
        let restored = try reopened.namespace("offline").read(key)
        try require(restored?.value == record && record.items == 1 && record.batches == 2, "Result after restart")
        let timeline = spans.snapshot()
        try require(timeline.count == 3 && timeline.allSatisfy { $0.duration != nil }, "Missing span boundary")
        print("Folio   target \(choice.value) KiB")
        print("Harbor  expired \(first.removedLogicalBytes) B, LRU \(second.removedLogicalBytes) B")
        print("Contour content \(before.logicalBytes) → \(after.logicalBytes) B, directory \(entireDirectory.total.logicalBytes) B")
        print("Pulse   \(timeline.count) closed spans")
        print("Strata  \(final.logBytes) B after compaction, reopened and checked")
    }
}
