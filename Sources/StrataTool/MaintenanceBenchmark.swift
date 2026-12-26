import Foundation
import Strata

private func instant() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

struct ConcurrentLatency: Encodable {
    let requests: Int
    let p50Micros: Double
    let p95Micros: Double
    let p99Micros: Double
    let maximumMicros: Double

    init(_ samples: [UInt64]) throws {
        guard !samples.isEmpty else { throw StoreError.invalidBatch }
        let ordered = samples.sorted()
        func quantile(_ p: Int) -> Double {
            Double(ordered[(ordered.count * p + 99) / 100 - 1]) / 1_000
        }
        requests = samples.count
        p50Micros = quantile(50)
        p95Micros = quantile(95)
        p99Micros = quantile(99)
        maximumMicros = quantile(100)
    }
}

struct MaintenanceTrial: Encodable {
    let liveKeys: Int
    let valueBytes: Int
    let durability: String
    let logBytesBefore: Int64
    let logBytesAfter: Int64
    let fixedRequests: Bool
    let workloadMicros: Double
    let completionMicros: Double
    let captureMicros: Double
    let buildMicros: Double
    let publishAndCleanupMicros: Double
    let reads: ConcurrentLatency
    let writes: ConcurrentLatency
    #if !STRATA_BASELINE
    let details: CompactionMetrics
    #endif
}

/// Lock only to sample the stop bit and publish the finished array. Never hold it during store calls.
private final class Traffic: @unchecked Sendable {
    private let lock = NSLock()
    private let ready = DispatchSemaphore(value: 0)
    private let done = DispatchGroup()
    private var stopping = false
    private var latencies: [UInt64] = []
    private var error: Error?

    private func shouldStop() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopping
    }

    func start(limit: Int, _ action: @escaping (Int) throws -> Void) {
        done.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { self.done.leave() }
            var times: [UInt64] = []
            do {
                while !self.shouldStop() && times.count < limit {
                    let call = times.count
                    let start = instant()
                    try action(call)
                    times.append(instant() - start)
                    if call == 0 { self.ready.signal() }
                }
            } catch {
                self.lock.lock()
                self.error = error
                self.lock.unlock()
                self.ready.signal()
            }
            self.lock.lock()
            self.latencies = times
            self.lock.unlock()
        }
    }

    func waitForFirstRequest() {
        ready.wait()
    }

    func stop() {
        lock.lock()
        stopping = true
        lock.unlock()
    }

    func samples() throws -> [UInt64] {
        done.wait()
        lock.lock()
        defer { lock.unlock() }
        if let error { throw error }
        return latencies
    }
}

func runMaintenanceBenchmark(directory: URL, fixedRequests: Bool = false) throws -> MaintenanceTrial {
    guard !FileManager.default.fileExists(atPath: directory.path) else { throw StoreError.destinationExists }
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    let store = try KVStore(directory: directory, durability: .synchronized)
    defer { store.close() }
    let count = 12_000
    let payload = Data(repeating: 0x41, count: 256)
    for _ in 0..<2 {
        for start in stride(from: 0, to: count, by: 500) {
            try store.writeBatch((start..<(start + 500)).map { .put("key-\($0)", payload) })
        }
    }
    let initial = try store.statistics().logBytes
    let reads = Traffic(), writes = Traffic()
    var captured: UInt64 = 0
    var trafficStarted: UInt64 = 0
    var built: UInt64 = 0
    var published: UInt64 = 0
    func startTraffic() {
        reads.start(limit: fixedRequests ? 120_000 : 250_000) { i in
            guard try store.get("key-\((i * 7919) % count)") == payload else { throw StoreError.invalidBatch }
        }
        writes.start(limit: fixedRequests ? 1_500 : 250_000) { i in
            try store.put("delta-\(i % 64)", value: Data(String(i).utf8))
        }
        reads.waitForFirstRequest()
        writes.waitForFirstRequest()
    }
    func observe(_ progress: CompactionProgress) {
        switch progress {
        case .captured:
            captured = instant()
            if !fixedRequests { startTraffic() }
            trafficStarted = instant()
        case .built: built = instant()
        case .published:
            published = instant()
            if !fixedRequests {
                reads.stop()
                writes.stop()
            }
        }
    }
    let workloadStart = instant()
    if fixedRequests { startTraffic() }
    defer {
        reads.stop()
        writes.stop()
    }
    let start = instant()
    #if STRATA_BASELINE
    try store.compact(progress: observe)
    #else
    guard let details = try store.compactReporting(progress: observe).metrics else { throw StoreError.invalidBatch }
    #endif
    let readSamples = try reads.samples()
    let writeSamples = try writes.samples()
    // Do not sort one series while the other thread is still running.
    let completed = Double(instant() - workloadStart) / 1_000
    let r = try ConcurrentLatency(readSamples)
    let w = try ConcurrentLatency(writeSamples)
    let elapsed = Double(instant() - workloadStart) / 1_000
    guard !fixedRequests || (r.requests == 120_000 && w.requests == 1_500) else { throw StoreError.invalidBatch }
    let final = try store.statistics().logBytes
    store.close()
    let reopened = try KVStore(directory: directory, recovery: .strict)
    defer { reopened.close() }
    guard try reopened.statistics().logBytes == final,
          try reopened.get("key-11999") == payload,
          try reopened.statistics().sequence == UInt64(48 + w.requests) else {
        throw StoreError.invalidManifest
    }
    // Check the latest acknowledged write for each key, including those that wrapped many times.
    for slot in 0..<min(w.requests, 64) {
        let last = slot + ((w.requests - 1 - slot) / 64) * 64
        guard try reopened.get("delta-\(slot)") == Data(String(last).utf8) else {
            throw StoreError.invalidManifest
        }
    }
    let capture = Double(captured - start) / 1_000
    let build = Double(built - trafficStarted) / 1_000
    let publish = Double(published - built) / 1_000
    #if STRATA_BASELINE
    return MaintenanceTrial(liveKeys: count, valueBytes: payload.count, durability: "synchronized",
                            logBytesBefore: initial, logBytesAfter: final, fixedRequests: fixedRequests,
                            workloadMicros: elapsed, completionMicros: completed, captureMicros: capture,
                            buildMicros: build, publishAndCleanupMicros: publish, reads: r, writes: w)
    #else
    return MaintenanceTrial(liveKeys: count, valueBytes: payload.count, durability: "synchronized",
                            logBytesBefore: initial, logBytesAfter: final, fixedRequests: fixedRequests,
                            workloadMicros: elapsed, completionMicros: completed, captureMicros: capture,
                            buildMicros: build, publishAndCleanupMicros: publish, reads: r, writes: w, details: details)
    #endif
}
