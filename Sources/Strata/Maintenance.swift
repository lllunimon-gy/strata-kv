import Foundation

public struct MaintenancePolicy: Equatable {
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
              (0...1).contains(minimumReclaimableRatio), (3...8191).contains(segmentThreshold) else {
            throw StoreError.invalidConfiguration
        }
    }
}

public enum MaintenanceReason: String, Codable {
    case reclaimableSpace, segmentCount
}

public struct MaintenanceReport: Codable, Equatable {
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
        var live: [String: Location] = [:]
        live.reserveCapacity(index.count)
        var visited = 0
        for (key, location) in index {
            if visited % 1024 == 0 { try check() }
            visited += 1
            if location.expiration.map({ $0 > time }) ?? true { live[key] = location }
        }
        return live
    }

    func report(policy: MaintenancePolicy, check: () throws -> Void = {}) throws -> MaintenanceReport {
        try policy.validate()
        guard time.isFinite else { throw StoreError.invalidExpiration }
        var visibleBytes: Int64 = 0
        var expiredBytes: Int64 = 0
        var live: [String] = []
        live.reserveCapacity(index.count)
        var visited = 0
        for (key, location) in index {
            if visited % 1024 == 0 { try check() }
            visited += 1
            if location.expiration.map({ $0 > time }) ?? true {
                visibleBytes += Int64(location.length)
                live.append(key)
            } else {
                expiredBytes += Int64(location.length)
            }
        }
        // Frame packing depends on the actual sorted UTF-8 keys and on both batch limits.
        var layout = CheckpointLayout()
        try check()
        for (position, key) in live.sorted().enumerated() {
            if position % 1024 == 0 { try check() }
            guard let location = index[key] else { throw StoreError.invalidManifest }
            layout.append(key: key, valueLength: location.length)
        }
        let projected = layout.bytes + Int64(JournalCodec.headerSize)
        let saving = max(0, logBytes - projected)
        let ratio = logBytes > 0 ? Double(saving) / Double(logBytes) : 0
        var reasons: [MaintenanceReason] = []
        if saving > 0 && saving >= policy.minimumReclaimableBytes && ratio >= policy.minimumReclaimableRatio {
            reasons.append(.reclaimableSpace)
        }
        if segments >= policy.segmentThreshold { reasons.append(.segmentCount) }
        return MaintenanceReport(sequence: sequence, segments: segments, logBytes: logBytes,
                                 visibleKeys: live.count, visibleValueBytes: visibleBytes,
                                 expiredKeys: index.count - live.count, expiredValueBytes: expiredBytes,
                                 checkpointFrames: layout.frames, estimatedCheckpointBytes: layout.bytes,
                                 projectedLogBytes: projected, reclaimableBytes: saving,
                                 reclaimableRatio: ratio, reasons: reasons)
    }
}

/// Shared by the estimator and the writer. Each record costs a 25-byte operation header.
struct CheckpointLayout {
    private var payload = 0
    private var operations = 0
    private(set) var bytes = Int64(JournalCodec.headerSize)
    private(set) var frames = 0

    /// Returns true when the writer must flush a nonempty preceding frame first.
    @discardableResult
    mutating func append(key: String, valueLength: Int) -> Bool {
        let length = 25 + key.utf8.count + valueLength
        let split = payload + length > JournalCodec.maximumPayload || operations == JournalCodec.maximumOperations
        if split {
            payload = 0
            operations = 0
        }
        if operations == 0 {
            frames += 1
            bytes += Int64(JournalCodec.frameHeaderSize + 16)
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
