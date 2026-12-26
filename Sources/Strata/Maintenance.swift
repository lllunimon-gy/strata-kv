import Foundation

public struct MaintenancePolicy: Equatable, Sendable {
    public let minimumReclaimableBytes: Int64
    public let minimumReclaimableRatio: Double
    /// A clean checkpoint still needs two files. Thresholds start at three.
    public let segmentThreshold: Int

    public init(minimumReclaimableBytes: Int64 = 1024 * 1024, minimumReclaimableRatio: Double = 0.30,
                segmentThreshold: Int = 16) {
        self.minimumReclaimableBytes = minimumReclaimableBytes
        self.minimumReclaimableRatio = minimumReclaimableRatio
        self.segmentThreshold = segmentThreshold
    }

    func validate() throws {
        guard minimumReclaimableBytes >= 0, minimumReclaimableRatio.isFinite,
              (0...1).contains(minimumReclaimableRatio), (3..<Manifest.maximumFiles).contains(segmentThreshold) else {
            throw StoreError.invalidConfiguration
        }
    }
}

public enum MaintenanceReason: String, Codable, Sendable {
    case reclaimableSpace, segmentCount
}

public struct MaintenanceReport: Codable, Equatable, Sendable {
    public let sequence: UInt64
    public let segments: Int
    public let logBytes: Int64
    public let visibleKeys: Int
    public let visibleValueBytes: Int64
    public let expiredKeys: Int
    public let expiredValueBytes: Int64
    public let checkpointFrames: Int
    public let estimatedCheckpointBytes: Int64
    /// Newly created log bytes before retirement, excluding concurrent writes and metadata.
    public let projectedLogBytes: Int64
    public let reclaimableBytes: Int64
    public let reclaimableRatio: Double
    public let reasons: [MaintenanceReason]
    public var shouldCompact: Bool { !reasons.isEmpty }
}

struct MaintenanceInput {
    let index: [String: Location]
    let time: TimeInterval
    let sequence: UInt64
    let segments: Int
    let logBytes: Int64

    func liveEntries(check: () throws -> Void) throws -> [String: Location] {
        var visited = 0
        return try index.filter { item in
            if visited % 1024 == 0 { try check() }
            visited += 1
            return item.value.expiration.map { $0 > time } ?? true
        }
    }

    func report(policy: MaintenancePolicy, check: () throws -> Void = {}) throws -> MaintenanceReport {
        try policy.validate()
        guard time.isFinite else { throw StoreError.invalidExpiration }
        var visibleBytes: Int64 = 0
        var expiredBytes: Int64 = 0
        var liveCount = 0
        var payloadBytes: Int64 = 0
        var largestRecord = 0
        var visited = 0
        for (key, location) in index {
            if visited % 1024 == 0 { try check() }
            visited += 1
            if location.expiration.map({ $0 > time }) ?? true {
                visibleBytes += Int64(location.length)
                liveCount += 1
                let length = CheckpointLayout.length(key: key, valueLength: location.length)
                payloadBytes += Int64(length)
                largestRecord = max(largestRecord, length)
            } else {
                expiredBytes += Int64(location.length)
            }
        }
        try check()
        let frameCount: Int
        let checkpointBytes: Int64
        // If every set of 4096 records fits the byte limit, key order cannot change frame count.
        // The total payload may also fit a single frame, even for one very large record.
        if largestRecord <= JournalCodec.maximumPayload / JournalCodec.maximumOperations
            || payloadBytes <= Int64(JournalCodec.maximumPayload) {
            let limit = JournalCodec.maximumOperations
            frameCount = liveCount / limit + (liveCount % limit == 0 ? 0 : 1)
            checkpointBytes = Int64(JournalCodec.headerSize) + payloadBytes
                + Int64(frameCount) * CheckpointLayout.frameOverhead
        } else {
            var layout = CheckpointLayout()
            let sorted = index.compactMap { key, location -> String? in
                if let expiry = location.expiration, expiry <= time { return nil }
                return key
            }.sorted()
            try check()
            for (position, key) in sorted.enumerated() {
                if position % 1024 == 0 { try check() }
                guard let location = index[key] else { throw StoreError.invalidManifest }
                layout.append(key: key, valueLength: location.length)
            }
            frameCount = layout.frames
            checkpointBytes = layout.bytes
        }
        let projected = checkpointBytes + Int64(JournalCodec.headerSize)
        let saving = max(0, logBytes - projected)
        let ratio = logBytes > 0 ? Double(saving) / Double(logBytes) : 0
        var reasons: [MaintenanceReason] = []
        if saving > 0 && saving >= policy.minimumReclaimableBytes && ratio >= policy.minimumReclaimableRatio {
            reasons.append(.reclaimableSpace)
        }
        if segments >= policy.segmentThreshold { reasons.append(.segmentCount) }
        return MaintenanceReport(sequence: sequence, segments: segments, logBytes: logBytes,
                                 visibleKeys: liveCount, visibleValueBytes: visibleBytes,
                                 expiredKeys: index.count - liveCount, expiredValueBytes: expiredBytes,
                                 checkpointFrames: frameCount, estimatedCheckpointBytes: checkpointBytes,
                                 projectedLogBytes: projected, reclaimableBytes: saving,
                                 reclaimableRatio: ratio, reasons: reasons)
    }
}

/// Shared by the estimator and the writer. Each record costs a 25-byte operation header.
struct CheckpointLayout {
    static let frameOverhead = Int64(JournalCodec.frameHeaderSize + 16)
    static func length(key: String, valueLength: Int) -> Int { 25 + key.utf8.count + valueLength }

    private var payload = 0
    private var operations = 0
    private(set) var bytes = Int64(JournalCodec.headerSize)
    private(set) var frames = 0

    /// Returns true when the writer must flush a nonempty preceding frame first.
    @discardableResult
    mutating func append(key: String, valueLength: Int) -> Bool {
        let length = Self.length(key: key, valueLength: valueLength)
        let split = payload + length > JournalCodec.maximumPayload || operations == JournalCodec.maximumOperations
        if split {
            payload = 0
            operations = 0
        }
        if operations == 0 {
            frames += 1
            bytes += Self.frameOverhead
        }
        operations += 1
        payload += length
        bytes += Int64(length)
        return split
    }
}

extension KVStore {
    func maintenanceInput() throws -> MaintenanceInput {
        try locked {
            _ = try openFile()
            return MaintenanceInput(index: state.index, time: try timeLocked(), sequence: state.sequence,
                                    segments: files.count, logBytes: logBytes)
        }
    }

    /// Point-in-time planning with no file creation, rotation or sync.
    public func maintenanceReport(policy: MaintenancePolicy = MaintenancePolicy()) throws -> MaintenanceReport {
        try maintenanceInput().report(policy: policy)
    }

    /// Inspect a quiescent v2 directory without opening a writer or repairing its tail.
    public static func maintenanceReport(directory: URL, policy: MaintenancePolicy = MaintenancePolicy(),
                                         asOf: Date = Date()) throws -> MaintenanceReport {
        try policy.validate()
        let loaded = try JournalSet.load(directory)
        guard loaded.state.format == 2 else { throw StoreError.legacyFormat }
        guard loaded.tail == 0 else { throw StoreError.incompleteTail(bytes: loaded.tail) }
        return try MaintenanceInput(index: loaded.state.index, time: asOf.timeIntervalSince1970,
                                    sequence: loaded.state.sequence, segments: loaded.files.count,
                                    logBytes: loaded.bytes).report(policy: policy)
    }
}
