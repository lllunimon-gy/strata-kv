import XCTest
@testable import Strata

final class MaintenanceTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let fm = FileManager.default
    private let low = MaintenancePolicy(minimumReclaimableBytes: 1, minimumReclaimableRatio: 0)

    override func tearDownWithError() throws {
        if fm.fileExists(atPath: root.path) { try fm.removeItem(at: root) }
    }

    private func contents() throws -> [String: Data] {
        var files: [String: Data] = [:]
        for name in try fm.contentsOfDirectory(atPath: root.path) {
            files[name] = try Data(contentsOf: root.appendingPathComponent(name))
        }
        return files
    }

    func testEmptyTinyAndCleanLogsDoNotRotate() throws {
        let store = try KVStore(directory: root)
        let empty = try contents()
        let report = try store.maintenanceReport(policy: low)
        XCTAssertEqual(report.logBytes, 24)
        XCTAssertEqual(report.projectedLogBytes, 48)
        XCTAssertEqual(report.reclaimableBytes, 0)
        XCTAssertFalse(report.shouldCompact)
        XCTAssertNil(try store.compactIfNeeded(policy: low))
        XCTAssertEqual(try contents(), empty)
        try store.put("a", value: Data([1]))
        try store.put("a", value: Data([2]))
        let tiny = try contents()
        XCTAssertNil(try store.compactIfNeeded())
        XCTAssertEqual(try contents(), tiny)
        let planned = try store.maintenanceReport(policy: low)
        XCTAssertEqual(planned.reasons, [.reclaimableSpace])
        let run = try XCTUnwrap(store.compactIfNeeded(policy: low))
        XCTAssertEqual(run.checkpointBytes, planned.estimatedCheckpointBytes)
        XCTAssertEqual(try store.statistics().logBytes, planned.projectedLogBytes)
        let clean = try contents()
        XCTAssertNil(try store.compactIfNeeded(policy: low))
        XCTAssertEqual(try contents(), clean)
        XCTAssertEqual(try store.statistics().segments, 2)
        XCTAssertEqual(try store.get("a"), Data([2]))
    }

    func testPolicyCombinesBytesAndRatioAndValidatesThresholds() throws {
        let store = try KVStore(directory: root)
        for i in 0..<8 { try store.put("k", value: Data([UInt8(i)])) }
        let current = try store.maintenanceReport(policy: low)
        XCTAssertTrue(current.reclaimableRatio > 0 && current.reclaimableRatio < 1)
        for policy in [MaintenancePolicy(minimumReclaimableBytes: current.reclaimableBytes + 1, minimumReclaimableRatio: 0),
                       MaintenancePolicy(minimumReclaimableBytes: 0, minimumReclaimableRatio: 1)] {
            XCTAssertNil(try store.compactIfNeeded(policy: policy))
        }
        for invalid in [MaintenancePolicy(minimumReclaimableBytes: -1), MaintenancePolicy(minimumReclaimableRatio: .nan),
                        MaintenancePolicy(minimumReclaimableRatio: 1.01), MaintenancePolicy(segmentThreshold: 2)] {
            XCTAssertThrowsError(try store.compactIfNeeded(policy: invalid))
        }
        XCTAssertEqual(try store.statistics().segments, 1)
    }

    func testEstimateTracksUTF8FrameLimitsAndExpirationAtCutoff() throws {
        var time: Double = 100
        let store = try KVStore(directory: root, durability: .buffered, now: { Date(timeIntervalSince1970: time) })
        try store.put("失效", value: Data(repeating: 11, count: 512), ttl: 1)
        try store.writeBatch((0..<4096).map { .put("书签-\($0)", Data([1, 2, 3])) })
        try store.put("书签-尾", value: Data([4]))
        time = 101
        let report = try store.maintenanceReport(policy: low)
        XCTAssertEqual(report.expiredKeys, 1)
        XCTAssertEqual(report.expiredValueBytes, 512)
        XCTAssertEqual(report.visibleKeys, 4097)
        XCTAssertEqual(report.checkpointFrames, 2)
        let result = try XCTUnwrap(store.compactIfNeeded(policy: low))
        XCTAssertEqual(result.checkpointBytes, report.estimatedCheckpointBytes)
        XCTAssertEqual(try store.statistics().logBytes, report.projectedLogBytes)
        store.close()
        let reopened = try KVStore(directory: root, now: { Date(timeIntervalSince1970: 80) })
        XCTAssertNil(try reopened.get("失效"))
        XCTAssertEqual(try reopened.get("书签-尾"), Data([4]))
    }

    func testFrameLayoutHandlesMaximumValueWithoutOversizingPayload() {
        var layout = CheckpointLayout()
        XCTAssertFalse(layout.append(key: "a", valueLength: JournalCodec.maximumValue))
        XCTAssertTrue(layout.append(key: "b", valueLength: JournalCodec.maximumValue))
        XCTAssertEqual(layout.frames, 2)
        XCTAssertEqual(layout.bytes, 24 + 2 * (44 + 26 + Int64(JournalCodec.maximumValue)))
    }

    func testSegmentPressureIsIndependentAndDoesNotImmediatelyRepeat() throws {
        let store = try KVStore(directory: root, segmentBytes: 128)
        for n in 0..<3 { try store.put("k\(n)", value: Data([1])) }
        let policy = MaintenancePolicy(segmentThreshold: 3)
        XCTAssertEqual(try store.maintenanceReport(policy: policy).reasons, [.segmentCount])
        XCTAssertNotNil(try store.compactIfNeeded(policy: policy))
        XCTAssertNil(try store.compactIfNeeded(policy: policy))
        XCTAssertEqual(try store.keys().count, 3)
    }

    func testReadOnlyReportDoesNotRepairOrCreateAManifest() throws {
        let file = root.appendingPathComponent("store.log")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        try JournalCodec.fileHeader().write(to: file)
        let before = try contents()
        XCTAssertEqual(try KVStore.maintenanceReport(directory: root).visibleKeys, 0)
        XCTAssertEqual(try contents(), before)
        try (JournalCodec.fileHeader() + Data([0x41])).write(to: file)
        let broken = try contents()
        XCTAssertThrowsError(try KVStore.maintenanceReport(directory: root)) {
            XCTAssertEqual($0 as? StoreError, .incompleteTail(bytes: 1))
        }
        XCTAssertEqual(try contents(), broken)
    }
}

extension MaintenanceTests {
    func testLayoutFallsBackToKeyOrderWhenThePayloadLimitCanBind() throws {
        // A, B do not fit together. B and C fit. D needs a third frame. No large Data allocation.
        var records: [String: Location] = [:]
        for (key, length) in [("d", 8), ("b", 8), ("c", 7), ("a", 8), ("e", 8)] {
            records[key] = Location(offset: 0, length: length * 1024 * 1024, revision: 1,
                                    expiration: key == "e" ? 50 : nil)
        }
        let input = MaintenanceInput(index: records, time: 100, sequence: 1, segments: 3, logBytes: 50_000_000)
        let report = try input.report(policy: MaintenancePolicy())
        XCTAssertEqual(report.expiredKeys, 1)
        XCTAssertEqual(report.visibleKeys, 4)
        XCTAssertEqual(report.checkpointFrames, 3)
        let expectedBytes = 31 * 1_048_576 + 4 * 26 + 3 * 44 + 48
        XCTAssertEqual(report.projectedLogBytes, Int64(expectedBytes))
    }

    func testManySmallRecordsUseOnlyTheOperationLimit() throws {
        let count = 8201
        var records: [String: Location] = [:]
        for i in 0..<count {
            let key = "k\(i)"
            records[key] = Location(offset: 0, length: 4096 - 25 - key.utf8.count, revision: 1, expiration: nil)
        }
        let input = MaintenanceInput(index: records, time: 100, sequence: 1, segments: 5, logBytes: 50_000_000)
        let report = try input.report(policy: MaintenancePolicy())
        XCTAssertEqual(report.checkpointFrames, 3)
        XCTAssertEqual(report.projectedLogBytes, Int64(count * 4096 + 3 * 44 + 48))
    }
}

extension MaintenanceTests {
    func testActualManifestLimitRejectsOneExtraNameWithoutReplacingTheOldManifest() throws {
        XCTAssertEqual(Manifest.maximumFiles, 8192)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let names = (0..<Manifest.maximumFiles).map { _ in "segment-\(UUID().uuidString).log" }
        try Manifest(generation: 17, files: names).publish(root)
        XCTAssertEqual(try Manifest.read(root)?.files, names)
        let tooMany = Manifest(generation: 18, files: names + ["store.log"])
        XCTAssertThrowsError(try tooMany.publish(root)) {
            XCTAssertEqual($0 as? StoreError, .invalidManifest)
        }
        XCTAssertEqual(try Manifest.read(root)?.generation, 17)
        XCTAssertNoThrow(try MaintenancePolicy(segmentThreshold: Manifest.maximumFiles - 1).validate())
        XCTAssertThrowsError(try MaintenancePolicy(segmentThreshold: Manifest.maximumFiles).validate())
    }
}
