import XCTest
@testable import Strata

final class EngineTests: XCTestCase {
    var root: URL!
    override func setUp() { root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }
    func testSegmentedModelSurvivesReopenAndCompaction() throws {
        let store = try KVStore(directory: root, durability: .buffered, segmentBytes: 256)
        var model: [String: Data] = [:]
        for n in 0..<200 {
            let key = "k\(n % 19)"
            if n % 4 == 0 { try store.delete(key); model[key] = nil }
            else { let value = Data("v\(n)".utf8); try store.put(key, value: value); model[key] = value }
        }
        XCTAssertGreaterThan(try store.statistics().segments, 10)
        store.close()
        let reopened = try KVStore(directory: root, segmentBytes: 256)
        XCTAssertEqual(try reopened.keys(), model.keys.sorted())
        for (key, value) in model { XCTAssertEqual(try reopened.get(key), value) }
        let revision = try reopened.statistics().sequence
        try reopened.compact()
        XCTAssertEqual(try reopened.statistics().segments, 2)
        XCTAssertEqual(try reopened.statistics().sequence, revision)
        try reopened.put("after", value: Data([7]))
        reopened.close()
        let final = try KVStore(directory: root)
        for (key, value) in model { XCTAssertEqual(try final.get(key), value) }
        XCTAssertEqual(try final.get("after"), Data([7]))
    }
    func testRotationFailureHasRecoverableManifest() throws {
        enum Stop: Error { case stop }
        for stage in [WriteStage.rotationReady, .rotationPublished] {
            let url = root.appendingPathComponent(stage.rawValue)
            let store = try KVStore(directory: url, segmentBytes: 128, fault: { if $0 == stage { throw Stop.stop } })
            try store.put("a", value: Data([1]))
            XCTAssertThrowsError(try store.put("b", value: Data([2])))
            store.close()
            let reopened = try KVStore(directory: url)
            XCTAssertEqual(try reopened.get("a"), Data([1]))
            XCTAssertNil(try reopened.get("b"))
            try reopened.put("c", value: Data([3]))
            XCTAssertEqual(try reopened.get("c"), Data([3]))
        }
    }
    func testSealedTailRefusedAndActiveTailRepairable() throws {
        let store = try KVStore(directory: root, segmentBytes: 128)
        try store.put("a", value: Data([1])); try store.put("b", value: Data([2])); store.close()
        let names = try XCTUnwrap(Manifest.read(root)).files
        let sealed = try FileRef(root.appendingPathComponent(names[0]), access: .appendExisting)
        let oldSize = try sealed.size
        try sealed.append(Data([0]))
        XCTAssertThrowsError(try KVStore(directory: root))
        XCTAssertThrowsError(try KVStore.repairIncompleteTail(directory: root))
        XCTAssertEqual(try sealed.size, oldSize + 1)
        try sealed.truncate(to: oldSize)
        let active = try FileRef(root.appendingPathComponent(names.last!), access: .appendExisting)
        try active.append(Data([0, 1]))
        XCTAssertEqual(try KVStore.inspect(directory: root).incompleteTailBytes, 2)
        XCTAssertEqual(try KVStore.repairIncompleteTail(directory: root).removedTailBytes, 2)
        XCTAssertEqual(try KVStore.verify(directory: root).keys, 2)
    }
    func testManifestChecksumAndUnsafeNamesAreRejected() throws {
        let store = try KVStore(directory: root); store.close()
        let url = root.appendingPathComponent(Manifest.filename)
        let good = try Data(contentsOf: url)
        var envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: good) as? [String: Any])
        let payload = try JSONEncoder().encode(Manifest(generation: 1, files: ["../outside.log"]))
        envelope["payload"] = payload.base64EncodedString()
        envelope["crc"] = JournalCodec.checksum(payload)
        try JSONSerialization.data(withJSONObject: envelope).write(to: url)
        XCTAssertThrowsError(try KVStore(directory: root))
        envelope["crc"] = UInt32(0)
        try JSONSerialization.data(withJSONObject: envelope).write(to: url)
        XCTAssertThrowsError(try KVStore.inspect(directory: root))
        try good.write(to: url)
        XCTAssertNoThrow(try KVStore(directory: root))
    }
    func testReadersSeeCommittedDataWhileWriterIsPaused() throws {
        let entered = expectation(description: "writer at partial frame")
        let finished = expectation(description: "writer completed")
        let readable = expectation(description: "read did not wait for writer")
        let release = DispatchSemaphore(value: 0)
        var pause = false
        let store = try KVStore(directory: root, fault: { stage in
            if pause && stage == .afterHeader { entered.fulfill(); _ = release.wait(timeout: .now() + 5) }
        })
        try store.put("a", value: Data([1])); pause = true
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            do { try store.put("a", value: Data([2])) } catch { XCTFail("\(error)") }
        }
        wait(for: [entered], timeout: 3)
        DispatchQueue.global().async {
            do {
                let value = try store.get("a")
                XCTAssertEqual(value, Data([1]))
            } catch { XCTFail("\(error)") }
            readable.fulfill()
        }
        wait(for: [readable], timeout: 2)
        release.signal()
        wait(for: [finished], timeout: 3)
        XCTAssertEqual(try store.get("a"), Data([2]))
    }
    func testCompactionPreservesConcurrentUpdatesDeletesAndSnapshots() async throws {
        let store = try KVStore(directory: root, segmentBytes: 256)
        try store.writeBatch([.put("update", Data([1])), .put("delete", Data([2])), .put("keep", Data([3]))])
        let snapshot = try store.snapshot()
        let report = try await store.compactInBackground { stage in
            if case .captured = stage {
                do {
                    try store.put("update", value: Data([9]))
                    try store.delete("delete")
                    for n in 0..<10 { try store.put("new-\(n)", value: Data([UInt8(n)])) }
                    XCTAssertThrowsError(try store.compact())
                } catch { XCTFail("\(error)") }
            }
        }
        XCTAssertEqual(report.capturedKeys, 3)
        XCTAssertTrue(report.cleanupFailures.isEmpty)
        XCTAssertEqual(try store.get("update"), Data([9])); XCTAssertNil(try store.get("delete"))
        XCTAssertEqual(try snapshot.get("update")?.value, Data([1]))
        XCTAssertEqual(try snapshot.get("delete")?.value, Data([2]))
        store.close()
        XCTAssertEqual(try snapshot.get("keep")?.value, Data([3]))
        let reopened = try KVStore(directory: root)
        XCTAssertEqual(try reopened.get("update"), Data([9])); XCTAssertNil(try reopened.get("delete"))
        XCTAssertEqual(try reopened.keys().count, 12)
    }
    func testCancelledCompactionLeavesUsableStore() async throws {
        let store = try KVStore(directory: root)
        try store.put("a", value: Data([1]))
        let captured = expectation(description: "captured")
        let release = DispatchSemaphore(value: 0)
        let task = Task {
            try await store.compactInBackground { progress in
                if case .captured = progress { captured.fulfill(); _ = release.wait(timeout: .now() + 5) }
            }
        }
        await fulfillment(of: [captured], timeout: 3)
        task.cancel(); release.signal()
        do { _ = try await task.value; XCTFail("expected cancellation") } catch is CancellationError {} catch { XCTFail("\(error)") }
        try store.put("b", value: Data([2]))
        store.close()
        XCTAssertEqual(try KVStore(directory: root).keys(), ["a", "b"])
    }
    func testCloseDuringCompactionRetainsLeaseUntilWorkerExits() async throws {
        let store = try KVStore(directory: root)
        try store.put("a", value: Data([1]))
        do {
            _ = try await store.compactInBackground { progress in
                if case .captured = progress {
                    store.close()
                    do { _ = try KVStore(directory: self.root); XCTFail("lease released too early") }
                    catch { XCTAssertEqual(error as? StoreError, .directoryInUse) }
                }
            }
            XCTFail("closed store cannot publish")
        } catch { XCTAssertEqual(error as? StoreError, .closed) }
        XCTAssertEqual(try KVStore(directory: root).get("a"), Data([1]))
    }
    func testSegmentedBackupIncludesCheckpointAndDelta() throws {
        let store = try KVStore(directory: root.appendingPathComponent("source"), segmentBytes: 128)
        for n in 0..<10 { try store.put("k\(n)", value: Data([UInt8(n)])) }
        try store.compact()
        try store.delete("k1"); try store.put("k2", value: Data([99]))
        let backup = root.appendingPathComponent("backup")
        _ = try store.backup(to: backup)
        try store.delete("k3")
        let restored = root.appendingPathComponent("restored")
        _ = try KVStore.restoreBackup(from: backup, to: restored)
        let copy = try KVStore(directory: restored)
        XCTAssertNil(try copy.get("k1")); XCTAssertEqual(try copy.get("k2"), Data([99]))
        XCTAssertEqual(try copy.get("k3"), Data([3]))
    }
    func testVacuumOnlyRemovesRecognizedOrphans() throws {
        let store = try KVStore(directory: root)
        let orphan = "segment-\(UUID().uuidString).log"
        for name in [orphan, "segment-not-owned.log", "repair-backup-example.log", "notes.txt"] {
            try Data([1]).write(to: root.appendingPathComponent(name))
        }
        XCTAssertEqual(try store.vacuumOrphans(), [orphan])
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("notes.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("repair-backup-example.log").path))
        XCTAssertNoThrow(try KVStore.verify(directory: root))
    }
    func testGroupedWriterCoalescesAndRejectsInvalidRequestIndependently() async throws {
        let store = try KVStore(directory: root)
        let writer = try GroupedWriter(store: store, maximumDelay: 1, maximumGroupRequests: 20)
        let done = expectation(description: "all callbacks"); done.expectedFulfillmentCount = 20
        for n in 0..<20 {
            writer.submit([.put("k\(n)", Data([UInt8(n)]))]) { result in
                if case .failure(let error) = result { XCTFail("\(error)") }; done.fulfill()
            }
        }
        let bad = expectation(description: "invalid request")
        writer.submit([.put("", Data())]) { result in
            if case .success = result { XCTFail("invalid key accepted") }; bad.fulfill()
        }
        await fulfillment(of: [done, bad], timeout: 3)
        XCTAssertEqual(try store.statistics().frameCount, 1)
        XCTAssertEqual(try store.statistics().syncCount, 2) // initial header + one group
        try await writer.close()
        do { try await writer.writeBatch([.put("late", Data())]); XCTFail("closed writer") }
        catch { XCTAssertEqual(error as? StoreError, .closed) }
        XCTAssertEqual(try store.keys().count, 20)
    }
    func testGroupAdmissionIsBoundedAndCloseDrainsAcceptedWrites() async throws {
        let store = try KVStore(directory: root)
        let writer = try GroupedWriter(store: store, maximumDelay: 1, maximumPendingBytes: 100, maximumPendingRequests: 1)
        let accepted = expectation(description: "accepted")
        writer.submit([.put("a", Data([1]))]) { result in
            if case .failure(let error) = result { XCTFail("\(error)") }; accepted.fulfill()
        }
        let refused = expectation(description: "backpressure")
        writer.submit([.put("b", Data([2]))]) { result in
            if case .failure(let error) = result { XCTAssertEqual(error as? StoreError, .queueFull) }
            else { XCTFail("queue not bounded") }; refused.fulfill()
        }
        try await writer.close()
        await fulfillment(of: [accepted, refused], timeout: 3)
        XCTAssertEqual(try store.get("a"), Data([1])); XCTAssertNil(try store.get("b"))
    }
    func testGroupedFailureResolvesEveryWaiter() async throws {
        enum Stop: Error { case stop }
        let store = try KVStore(directory: root, fault: { if $0 == .afterPayload { throw Stop.stop } })
        let writer = try GroupedWriter(store: store, maximumDelay: 1, maximumGroupRequests: 5)
        let done = expectation(description: "all failed"); done.expectedFulfillmentCount = 5
        for n in 0..<5 {
            writer.submit([.put("k\(n)", Data([1]))]) { result in
                if case .success = result { XCTFail("partial write acknowledged") }; done.fulfill()
            }
        }
        await fulfillment(of: [done], timeout: 3)
        store.close()
        XCTAssertEqual(try KVStore(directory: root).keys(), [])
    }
    func testCheckpointFlagsAndFramesAreChecksummed() throws {
        let store = try KVStore(directory: root)
        try store.put("a", value: Data([1])); try store.compact(); store.close()
        let name = try XCTUnwrap(Manifest.read(root)).files[0]
        let url = root.appendingPathComponent(name)
        var bytes = try Data(contentsOf: url)
        bytes[20] = 0
        try bytes.write(to: url)
        XCTAssertThrowsError(try KVStore(directory: root))
    }
    func testMissingManifestNeverSilentlyOpensAnOldOrEmptyDatabase() throws {
        for compact in [false, true] {
            let url = root.appendingPathComponent(compact ? "compacted" : "segmented")
            let store = try KVStore(directory: url, segmentBytes: 128)
            try store.put("a", value: Data([1])); try store.put("b", value: Data([2]))
            if compact { try store.compact() }
            store.close()
            let manifest = url.appendingPathComponent(Manifest.filename)
            let bytes = try Data(contentsOf: manifest)
            try FileManager.default.removeItem(at: manifest)
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path).sorted()
            XCTAssertThrowsError(try KVStore(directory: url))
            XCTAssertThrowsError(try KVStore.verify(directory: url))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: url.path).sorted(), names)
            try bytes.write(to: manifest)
            XCTAssertEqual(try KVStore(directory: url).get("b"), Data([2]))
        }
    }
}

extension EngineTests {
    func testConditionalPublicationOverlaysUpdatedDeletedAndReinsertedKeys() async throws {
        let store = try KVStore(directory: root, segmentBytes: 512)
        let value = Data(repeating: 7, count: 2048)
        for _ in 0..<3 { try store.put("replace", value: value) }
        try store.writeBatch([.put("remove", value), .put("stable", value), .put("return", value)])
        let original = try store.snapshot()
        let policy = MaintenancePolicy(minimumReclaimableBytes: 1, minimumReclaimableRatio: 0)
        let result = try await store.compactIfNeededInBackground(policy: policy) { status in
            do {
                switch status {
                case .captured:
                    try store.writeBatch([.delete("remove"), .delete("return"), .put("replace", Data([9]))])
                    for i in 0..<8 { try store.put("delta-\(i)", value: value) }
                case .built:
                    try store.put("return", value: Data([8]))
                    try store.writeBatch([.put("replace", Data([4])), .delete("replace")])
                    try store.put("expired", value: Data([5]), ttl: 3600)
                case .published:
                    try store.put("after", value: Data([6]))
                }
            } catch { XCTFail("\(error)") }
        }
        let metrics = try XCTUnwrap(result?.metrics)
        XCTAssertEqual(metrics.changedKeys, 12)
        XCTAssertEqual(metrics.overlappingLogBytes, metrics.logBytesBefore + metrics.logBytesAtPublication)
        XCTAssertEqual(try original.get("replace")?.value, value)
        XCTAssertEqual(try original.get("remove")?.value, value)
        XCTAssertEqual(try store.get("stable"), value)
        XCTAssertNil(try store.get("replace"))
        XCTAssertNil(try store.get("remove"))
        let expected = try store.statistics()
        store.close()
        let reopened = try KVStore(directory: root)
        XCTAssertEqual(try reopened.statistics().logBytes, expected.logBytes)
        XCTAssertEqual(try reopened.statistics().frameCount, expected.frameCount)
        XCTAssertEqual(try reopened.get("return"), Data([8]))
        XCTAssertEqual(try reopened.get("after"), Data([6]))
        XCTAssertEqual(try reopened.get("expired"), Data([5]))
        XCTAssertNil(try reopened.get("replace"))
        XCTAssertNil(try reopened.get("remove"))
        for i in 0..<8 { XCTAssertEqual(try reopened.get("delta-\(i)"), value) }
    }

    func testUncertainCompactionRequiresReopenBeforeWritingAgain() throws {
        enum Injected: Error { case stop }
        let store = try KVStore(directory: root, fault: { stage in
            if stage == .compactionReplaced { throw Injected.stop }
        })
        try store.put("original", value: Data([1]))
        XCTAssertThrowsError(try store.compact())
        XCTAssertThrowsError(try store.put("later", value: Data([2]))) {
            XCTAssertEqual($0 as? StoreError, .requiresReopen)
        }
        store.close()
        let reopened = try KVStore(directory: root)
        XCTAssertEqual(try reopened.get("original"), Data([1]))
        XCTAssertNil(try reopened.get("later"))
    }

    func testCancelledConditionalCompactionCanBeRetried() async throws {
        let store = try KVStore(directory: root)
        let policy = MaintenancePolicy(minimumReclaimableBytes: 1, minimumReclaimableRatio: 0)
        for i in 0..<8 { try store.put("k", value: Data([UInt8(i)])) }
        let built = expectation(description: "checkpoint built")
        let release = DispatchSemaphore(value: 0)
        let task = Task {
            try await store.compactIfNeededInBackground(policy: policy) { stage in
                if case .built = stage {
                    built.fulfill()
                    _ = release.wait(timeout: .now() + 10)
                }
            }
        }
        await fulfillment(of: [built], timeout: 5)
        try store.put("delta", value: Data([8]))
        task.cancel()
        release.signal()
        do { _ = try await task.value; XCTFail("cancelled") } catch is CancellationError {}
        XCTAssertNotNil(try store.compactIfNeeded(policy: policy))
        XCTAssertEqual(try store.get("delta"), Data([8]))
        XCTAssertEqual(try store.get("k"), Data([7]))
    }
}

extension EngineTests {
    func testWriterGateHandsOffToAlreadyWaitingWritersInOrder() {
        let gate = WriterGate()
        let completed = expectation(description: "admitted in order")
        completed.expectedFulfillmentCount = 6
        let values = AcquisitionOrder()
        gate.lock()
        for i in 0..<6 {
            DispatchQueue.global().async {
                gate.lock()
                values.append(i)
                gate.unlock()
                completed.fulfill()
            }
            let deadline = Date().addingTimeInterval(4)
            while gate.queuedWriters < i + 1 && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.001)
            }
            XCTAssertEqual(gate.queuedWriters, i + 1)
        }
        gate.unlock()
        wait(for: [completed], timeout: 5)
        XCTAssertEqual(values.snapshot(), Array(0..<6))
        XCTAssertEqual(gate.queuedWriters, 0)
    }
}

private final class AcquisitionOrder {
    private let lock = NSLock()
    private var values: [Int] = []
    func append(_ value: Int) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }
    func snapshot() -> [Int] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

extension EngineTests {
    func testRetirementPreservesAReplacementDirectoryWithContents() throws {
        let store = try KVStore(directory: root)
        try store.put("chapter", value: Data([7]))
        let original = root.appendingPathComponent("store.log")
        let saved = root.appendingPathComponent("held.log")
        let note = original.appendingPathComponent("notes")
        let fm = FileManager.default
        let report = try store.compactReporting { progress in
            guard case .built = progress else { return }
            do {
                try fm.moveItem(at: original, to: saved)
                try fm.createDirectory(at: original, withIntermediateDirectories: false)
                try Data([9]).write(to: note)
            } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(report.cleanupFailures, ["store.log"])
        XCTAssertEqual(try store.vacuumOrphans(), [])
        XCTAssertEqual(try Data(contentsOf: note), Data([9]))
        store.close()
        let reopened = try KVStore(directory: root)
        XCTAssertEqual(try reopened.get("chapter"), Data([7]))
    }

    func testRetirementPreservesRegularFileWithSameNameAndSize() throws {
        let store = try KVStore(directory: root)
        try store.put("chapter", value: Data([42]))
        let path = root.appendingPathComponent("store.log")
        let sentinel = Data(repeating: 99, count: try Data(contentsOf: path).count)
        let report = try store.compactReporting { progress in
            guard case .built = progress else { return }
            do { try sentinel.write(to: path, options: .atomic) }
            catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(report.cleanupFailures, ["store.log"])
        XCTAssertEqual(try Data(contentsOf: path), sentinel)
        XCTAssertEqual(try store.get("chapter"), Data([42]))
    }

    func testReplacedCheckpointIsNeitherPublishedNorUnlinked() throws {
        let store = try KVStore(directory: root)
        try store.put("chapter", value: Data([5]))
        let fm = FileManager.default
        var replaced: URL?
        XCTAssertThrowsError(try store.compactReporting { stage in
            guard case .built = stage else { return }
            do {
                let current = try XCTUnwrap(Manifest.read(self.root))
                let names = try fm.contentsOfDirectory(atPath: self.root.path)
                let name = try XCTUnwrap(names.first { Manifest.validName($0) && !current.files.contains($0) })
                let path = self.root.appendingPathComponent(name)
                try Data([1, 2, 3]).write(to: path, options: .atomic)
                replaced = path
            } catch { XCTFail("\(error)") }
        })
        let replacement = try XCTUnwrap(replaced)
        XCTAssertEqual(try Data(contentsOf: replacement), Data([1, 2, 3]))
        try store.put("after", value: Data([6]))
        store.close()
        let reopened = try KVStore(directory: root)
        XCTAssertEqual(try reopened.get("chapter"), Data([5]))
        XCTAssertEqual(try reopened.get("after"), Data([6]))
    }

    func testReplacedDeltaRefusesPublicationAndLaterWrites() throws {
        let store = try KVStore(directory: root)
        try store.put("chapter", value: Data([7]))
        let held = root.appendingPathComponent("held.log")
        var replaced: URL?
        let fm = FileManager.default
        XCTAssertThrowsError(try store.compactReporting { stage in
            guard case .built = stage else { return }
            do {
                try store.put("delta", value: Data([5]))
                let name = try XCTUnwrap(Manifest.read(self.root)?.files.last)
                let path = self.root.appendingPathComponent(name)
                try fm.moveItem(at: path, to: held)
                try Data([8]).write(to: path)
                replaced = path
            } catch { XCTFail("\(error)") }
        })
        XCTAssertThrowsError(try store.put("lost", value: Data([6]))) {
            XCTAssertEqual($0 as? StoreError, .requiresReopen)
        }
        store.close()
        let delta = try XCTUnwrap(replaced)
        XCTAssertEqual(try Data(contentsOf: delta), Data([8]))
        try fm.moveItem(at: delta, to: root.appendingPathComponent("unexpected.log"))
        try fm.moveItem(at: held, to: delta)
        let reopened = try KVStore(directory: root)
        XCTAssertEqual(try reopened.get("delta"), Data([5]))
        XCTAssertNil(try reopened.get("lost"))
    }
}

extension EngineTests {
    func testBrokenManifestLinkNeverLooksLikeASingleFileStore() throws {
        let store = try KVStore(directory: root)
        try store.put("chapter", value: Data([7]))
        store.close()
        let fm = FileManager.default
        let manifest = root.appendingPathComponent(Manifest.filename)
        let initial = root.appendingPathComponent("store.log")
        let original = try Data(contentsOf: initial)
        try fm.removeItem(at: manifest)
        try fm.createSymbolicLink(atPath: manifest.path, withDestinationPath: "lost.json")
        let names = try fm.contentsOfDirectory(atPath: root.path).sorted()
        XCTAssertThrowsError(try KVStore.inspect(directory: root))
        XCTAssertThrowsError(try KVStore.repairIncompleteTail(directory: root))
        XCTAssertThrowsError(try KVStore.migrateLegacy(directory: root))
        XCTAssertThrowsError(try KVStore(directory: root))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: manifest.path), "lost.json")
        XCTAssertEqual(try Data(contentsOf: initial), original)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), names)
    }

    func testReopenRefusesMissingReplacedAndAliasedFiles() throws {
        try ensureDirectory(root)
        let fm = FileManager.default
        let path = root.appendingPathComponent("store.log")
        let alias = root.appendingPathComponent("other.log")
        let original = try FileRef(path, access: .create)
        try original.append(Data([1]))
        XCTAssertThrowsError(try FileRef(path, access: .create))
        try fm.linkItem(at: path, to: alias)
        XCTAssertThrowsError(try original.reopenForAppending())
        XCTAssertEqual(try Data(contentsOf: alias), Data([1]))
        try fm.removeItem(at: path)
        XCTAssertThrowsError(try original.reopenForAppending())
        XCTAssertFalse(try hasDirectoryEntry(path))
        try Data([9]).write(to: path)
        XCTAssertThrowsError(try original.reopenForAppending())
        XCTAssertEqual(try Data(contentsOf: path), Data([9]))
        XCTAssertEqual(try Data(contentsOf: alias), Data([1]))
    }

    func testRepairDoesNotTruncateAHardLinkedLog() throws {
        let store = try KVStore(directory: root)
        try store.put("item", value: Data([4]))
        store.close()
        let fm = FileManager.default
        let log = root.appendingPathComponent("store.log")
        let alias = root.appendingPathComponent("shared.bin")
        try FileRef(log, access: .appendExisting).append(Data([1, 2]))
        let original = try Data(contentsOf: log)
        try fm.linkItem(at: log, to: alias)
        XCTAssertEqual(try KVStore.inspect(directory: root).incompleteTailBytes, 2)
        XCTAssertThrowsError(try KVStore.repairIncompleteTail(directory: root))
        XCTAssertThrowsError(try KVStore(directory: root))
        XCTAssertEqual(try Data(contentsOf: alias), original)
        try fm.removeItem(at: alias)
        XCTAssertEqual(try KVStore.repairIncompleteTail(directory: root).removedTailBytes, 2)
        XCTAssertEqual(try KVStore.verify(directory: root).keys, 1)
    }

    func testBackupRefusesADanglingDestinationLink() throws {
        let store = try KVStore(directory: root.appendingPathComponent("source"))
        defer { store.close() }
        let fm = FileManager.default
        let destination = root.appendingPathComponent("backup")
        try fm.createSymbolicLink(atPath: destination.path, withDestinationPath: "missing")
        XCTAssertThrowsError(try store.backup(to: destination)) {
            XCTAssertEqual($0 as? StoreError, .destinationExists)
        }
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: destination.path), "missing")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path).sorted(), ["backup", "source"])
    }
}

extension EngineTests {
    // A limit of three lets the test exercise the same boundary without exhausting the host's fds.
    func testAtSegmentLimitAppendStillWorksAndCompactionPublishesOnce() throws {
        let store = try KVStore(directory: root, durability: .buffered, segmentBytes: 128, segmentLimit: 3)
        try store.put("keep", value: Data([1]))
        try store.put("old", value: Data([2]))
        try store.put("old", value: Data([3]))
        let snapshot = try store.snapshot()
        let before = try XCTUnwrap(Manifest.read(root))
        XCTAssertEqual(before.files.count, 3)
        try store.delete("old")
        try store.put("next", value: Data([4]))
        XCTAssertEqual(try Manifest.read(root)?.files, before.files)
        let sequence = try store.statistics().sequence
        let policy = MaintenancePolicy(segmentThreshold: 3)
        let plan = try store.maintenanceReport(policy: policy)
        let report = try XCTUnwrap(store.compactIfNeeded(policy: policy) { phase in
            switch phase {
            case .captured, .built:
                do {
                    let value = try store.get("keep")
                    XCTAssertEqual(value, Data([1]))
                    let manifest = try Manifest.read(self.root)
                    XCTAssertEqual(manifest?.files, before.files)
                } catch { XCTFail("\(error)") }
                do {
                    try store.put("blocked", value: Data([5]))
                    XCTFail("Write admitted without a published delta")
                } catch { XCTAssertEqual(error as? StoreError, .compactionInProgress) }
            case .published: break
            }
        })
        let after = try XCTUnwrap(Manifest.read(root))
        XCTAssertEqual(after.generation, before.generation + 1)
        XCTAssertEqual(after.files.count, 2)
        XCTAssertEqual(report.retiredSegments, 3)
        XCTAssertTrue(report.cleanupFailures.isEmpty)
        XCTAssertEqual(report.metrics?.changedKeys, 0)
        XCTAssertEqual(report.metrics?.logBytesAtPublication, plan.projectedLogBytes)
        XCTAssertEqual(try store.statistics().sequence, sequence)
        XCTAssertEqual(try store.statistics().logBytes, plan.projectedLogBytes)
        XCTAssertEqual(try snapshot.get("old")?.value, Data([3]))
        XCTAssertNil(try store.get("old"))
        XCTAssertNil(try store.get("blocked"))
        XCTAssertNil(try store.compactIfNeeded(policy: policy))
        try store.put("after", value: Data([6]))
        let final = try store.statistics()
        try store.flush()
        store.close()
        let reopened = try KVStore(directory: root, recovery: .strict)
        defer { reopened.close() }
        XCTAssertEqual(try reopened.keys(), ["after", "keep", "next"])
        XCTAssertEqual(try reopened.get("after"), Data([6]))
        XCTAssertEqual(try reopened.statistics().sequence, sequence + 1)
        XCTAssertEqual(try reopened.statistics().frameCount, final.frameCount)
        XCTAssertEqual(try reopened.statistics().logBytes, final.logBytes)
    }

    func testCancellingAtLastSlotAndDuringRetryKeepsAuthoritativeLogs() async throws {
        let store = try KVStore(directory: root, segmentBytes: 128, segmentLimit: 3)
        try store.put("a", value: Data([1]))
        try store.put("b", value: Data([2]))
        for attempt in 0...1 {
            let previous = try XCTUnwrap(Manifest.read(root))
            let ready = expectation(description: "built-\(attempt)")
            let resume = DispatchSemaphore(value: 0)
            let task = Task {
                try await store.compactInBackground { progress in
                    if case .built = progress {
                        ready.fulfill()
                        _ = resume.wait(timeout: .now() + 5)
                    }
                }
            }
            await fulfillment(of: [ready], timeout: 4)
            task.cancel()
            resume.signal()
            do { _ = try await task.value; XCTFail("expected cancellation") }
            catch is CancellationError {} catch { XCTFail("\(error)") }
            let active = try XCTUnwrap(Manifest.read(root))
            XCTAssertEqual(active.files.count, 3)
            if attempt == 1 { XCTAssertEqual(active.files, previous.files) }
            XCTAssertTrue(try store.vacuumOrphans().isEmpty)
            try store.put("c", value: Data([UInt8(attempt)]))
        }
        store.close()
        let retry = try KVStore(directory: root, recovery: .strict, segmentBytes: 128, segmentLimit: 3)
        XCTAssertEqual(try retry.get("c"), Data([1]))
        try retry.compact()
        XCTAssertEqual(try retry.statistics().segments, 2)
        retry.close()
        XCTAssertEqual(try KVStore.verify(directory: root).keys, 3)
    }

    func testLastAvailableDeltaCanKeepReceivingWritesDuringCompaction() throws {
        let store = try KVStore(directory: root, segmentBytes: 128, segmentLimit: 3)
        try store.put("a", value: Data([1]))
        try store.put("b", value: Data([2]))
        let result = try store.compactReporting { progress in
            guard case .captured = progress else { return }
            do {
                try store.delete("b")
                for n in 0..<20 { try store.put("a", value: Data([UInt8(n)])) }
            } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(result.metrics?.changedKeys, 2)
        XCTAssertEqual(try store.statistics().segments, 2)
        store.close()
        let reopened = try KVStore(directory: root, recovery: .strict)
        defer { reopened.close() }
        XCTAssertEqual(try reopened.get("a"), Data([19]))
        XCTAssertNil(try reopened.get("b"))
        XCTAssertEqual(try reopened.statistics().sequence, 23)
    }

    func testFullManifestFailureBeforeAndAfterSwitchUsesTheCorrectAuthority() throws {
        enum Interruption: Error { case stop }
        for stage in [WriteStage.compactionReady, .compactionReplaced] {
            let url = root.appendingPathComponent(stage.rawValue)
            let store = try KVStore(directory: url, segmentBytes: 128,
                                    fault: { if $0 == stage { throw Interruption.stop } }, segmentLimit: 3)
            for n in 0..<3 { try store.put("k", value: Data([UInt8(n)])) }
            XCTAssertThrowsError(try store.compact())
            if stage == .compactionReady {
                XCTAssertEqual(try store.statistics().segments, 3)
                XCTAssertTrue(try store.vacuumOrphans().isEmpty)
                try store.put("more", value: Data([9]))
            } else {
                XCTAssertThrowsError(try store.put("more", value: Data([9]))) {
                    XCTAssertEqual($0 as? StoreError, .requiresReopen)
                }
            }
            store.close()
            let reopened = try KVStore(directory: url, recovery: .strict)
            XCTAssertEqual(try reopened.statistics().segments, stage == .compactionReady ? 3 : 2)
            XCTAssertEqual(try reopened.get("k"), Data([2]))
            XCTAssertEqual(try reopened.get("more"), stage == .compactionReady ? Data([9]) : nil)
            reopened.close()
        }
    }
}
