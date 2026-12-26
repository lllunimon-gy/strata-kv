// Compiled only in independent benchmark checkouts. Each process uses a single writer.
import Foundation
import Strata

struct Sample: Encodable {
    let p50: Double
    let p95: Double
    let p99: Double
    let mean: Double

    init(_ values: [UInt64]) {
        let ordered = values.sorted()
        func micros(_ percent: Int) -> Double {
            Double(ordered[(ordered.count * percent + 99) / 100 - 1]) / 1_000
        }
        p50 = micros(50)
        p95 = micros(95)
        p99 = micros(99)
        mean = Double(values.reduce(0, +)) / (Double(values.count) * 1_000)
    }
}

func profile(_ root: URL) throws -> [String: Sample] {
    guard !FileManager.default.fileExists(atPath: root.path) else { throw StoreError.destinationExists }
    let store = try KVStore(directory: root, durability: .synchronized)
    defer { store.close() }
    let count = 1_000
    let requests: [[Mutation]] = (0..<count).map { [.put("k\($0)", Data(repeating: 97, count: 256))] }
    let names = ["acquire", "prepare", "writev", "fsync", "indexAndUnlock", "outsideSync", "total"]
    var samples = names.map { _ in [UInt64]() }
    for i in samples.indices { samples[i].reserveCapacity(count) }
    let initial = try store.statistics()
    for request in requests {
        let start = DispatchTime.now().uptimeNanoseconds
        try store.writeBatch(request)
        let end = DispatchTime.now().uptimeNanoseconds
        let acquired = store.probeAcquired
        let writing = store.probeWriting
        let syncing = store.probeSyncing
        let synced = store.probeSynced
        let total = end - start
        let sync = synced - syncing
        let intervals = [acquired - start, writing - acquired, syncing - writing, sync,
                         end - synced, total - sync, total]
        for i in samples.indices { samples[i].append(intervals[i]) }
    }
    let stats = try store.statistics()
    guard stats.syncCount - initial.syncCount == count, stats.segments == 1,
          stats.keys == count, stats.frameCount == count else { throw StoreError.invalidBatch }
    return Dictionary(uniqueKeysWithValues: zip(names, samples.map(Sample.init)))
}

let profileResult = try profile(URL(fileURLWithPath: CommandLine.arguments[1]))
print(String(decoding: try JSONEncoder().encode(profileResult), as: UTF8.self))
