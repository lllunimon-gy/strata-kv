import Foundation

public enum CompactionProgress { case captured(keys: Int), built(keys: Int), published }

public struct CompactionMetrics: Codable {
    public let captureNanoseconds: UInt64
    public let buildNanoseconds: UInt64
    public let publicationWaitNanoseconds: UInt64
    public let publishNanoseconds: UInt64
    public let cleanupNanoseconds: UInt64
    public let changedKeys: Int
    public let logBytesBefore: Int64
    public let logBytesAtPublication: Int64
    /// File lengths immediately before retirement. Excludes manifests, orphans and held snapshots.
    public let overlappingLogBytes: Int64
}

public struct CompactionReport: Codable {
    public let capturedKeys: Int
    public let checkpointBytes: Int64
    public let retiredSegments: Int
    public let cleanupFailures: [String]
    /// Optional so reports written by earlier versions can still decode.
    public let metrics: CompactionMetrics?
}

private final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    func check() throws {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { throw CancellationError() }
    }
}

private struct CapturedLogs {
    let source: FileRef
    let live: [String: Location]
    let sequence: UInt64
    let files: [FileRef]
    let lease: DirectoryLease
    let fullManifest: Bool
    let frames: Int
    let bytes: Int64
}

private struct PublishedLogs {
    let wait: UInt64
    let duration: UInt64
    let changes: Int
    let bytes: Int64
}

private func tick() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

extension KVStore {
    public func compact(progress: (CompactionProgress) -> Void = { _ in }) throws {
        _ = try compactReporting(progress: progress)
    }

    /// Force a foreground rewrite and return the same metrics as background compaction.
    public func compactReporting(progress: (CompactionProgress) -> Void = { _ in }) throws -> CompactionReport {
        guard let result = try performCompaction(policy: nil, checkCancellation: {}, progress: progress) else {
            throw StoreError.invalidManifest
        }
        return result
    }

    /// Rechecks the policy under writerLock. A skipped operation does not rotate or write.
    @discardableResult
    public func compactIfNeeded(policy: MaintenancePolicy = MaintenancePolicy(),
                                progress: (CompactionProgress) -> Void = { _ in }) throws -> CompactionReport? {
        try performCompaction(policy: policy, checkCancellation: {}, progress: progress)
    }

    /// Cancellation before publication leaves the old manifest and its active delta usable.
    public func compactInBackground(progress: @escaping (CompactionProgress) -> Void = { _ in }) async throws -> CompactionReport {
        guard let result = try await runCompaction(policy: nil, progress: progress) else {
            throw StoreError.invalidManifest
        }
        return result
    }

    public func compactIfNeededInBackground(policy: MaintenancePolicy = MaintenancePolicy(),
                                            progress: @escaping (CompactionProgress) -> Void = { _ in }) async throws -> CompactionReport? {
        try await runCompaction(policy: policy, progress: progress)
    }

    private func runCompaction(policy: MaintenancePolicy?,
                               progress: @escaping (CompactionProgress) -> Void) async throws -> CompactionReport? {
        let cancellation = CancellationFlag()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    do {
                        continuation.resume(returning: try self.performCompaction(policy: policy,
                            checkCancellation: cancellation.check, progress: progress))
                    } catch { continuation.resume(throwing: error) }
                }
            }
        }, onCancel: { cancellation.cancel() })
    }

    private func capture(policy: MaintenancePolicy?, check: () throws -> Void) throws -> CapturedLogs? {
        writerLock.lock()
        defer { writerLock.unlock() }
        guard !compacting else { throw StoreError.compactionInProgress }
        try check()
        let input = try maintenanceInput()
        if let policy {
            let recommendation = try input.report(policy: policy, check: check)
            try check()
            guard recommendation.shouldCompact else { return nil }
        }
        let live = try input.liveEntries(check: check)
        let saved = try locked { () throws -> CapturedLogs in
            guard let lease else { throw StoreError.closed }
            return CapturedLogs(source: try openFile(), live: live, sequence: input.sequence,
                                files: files, lease: lease, fullManifest: files.count >= segmentLimit,
                                frames: state.frameCount, bytes: input.logBytes)
        }
        try check()
        do {
            if saved.fullManifest {
                // Keep the old manifest authoritative and readable. No intermediate rotation fits.
                if needsSync {
                    try saved.source.sync(durability == .fullSync ? .fullSync : .synchronized)
                    locked { syncCount += 1; needsSync = false }
                }
                exclusiveRewrite = true
            } else {
                try rotateLocked()
            }
        } catch {
            locked { poisoned = true }
            throw error
        }
        compacting = true
        compactionChanges = []
        return saved
    }

    private func performCompaction(policy: MaintenancePolicy?, checkCancellation: () throws -> Void,
                                   progress: (CompactionProgress) -> Void) throws -> CompactionReport? {
        try checkCancellation()
        let start = tick()
        guard let saved = try capture(policy: policy, check: checkCancellation) else { return nil }
        let captureTime = tick() - start
        defer {
            writerLock.lock()
            compactionChanges = nil
            compacting = false
            exclusiveRewrite = false
            writerLock.unlock()
            withExtendedLifetime(saved.lease) {}
        }
        progress(.captured(keys: saved.live.count))
        let buildStart = tick()
        try checkCancellation()
        let url = directory.appendingPathComponent("segment-\(UUID().uuidString).log")
        var mayHavePublished = false
        var freshDelta: FileRef?
        let output = try FileRef(url, access: .create)
        defer {
            if !mayHavePublished {
                try? output.unlinkIfOwned()
                try? freshDelta?.unlinkIfOwned()
            }
        }
        var checkpoint = try Rewriter.write(source: saved.source, index: saved.live, sequence: saved.sequence,
                                            to: output, checkpoint: true, checkCancellation: checkCancellation)
        if durability == .fullSync { try output.sync(.fullSync) }
        if saved.fullManifest {
            try checkCancellation()
            freshDelta = try newDelta(sequence: saved.sequence) // Also syncs the checkpoint's directory entry.
        } else {
            try syncDirectory(directory)
        }
        let checkpointBytes = try output.size
        guard checkpoint.validEnd == checkpointBytes, checkpoint.index.count == saved.live.count else {
            throw StoreError.invalidManifest
        }
        let buildTime = tick() - buildStart
        progress(.built(keys: checkpoint.index.count))
        try checkCancellation()
        let published = try install(saved: saved, output: output, freshDelta: freshDelta, checkpointBytes: checkpointBytes,
                                    checkpoint: &checkpoint, mayHavePublished: &mayHavePublished,
                                    check: checkCancellation)
        let cleanupStart = tick()
        var failures: [String] = []
        for file in saved.files {
            do { try file.unlinkIfOwned() }
            catch { failures.append(file.name) }
        }
        try? syncDirectory(directory)
        let metrics = CompactionMetrics(captureNanoseconds: captureTime, buildNanoseconds: buildTime,
                                        publicationWaitNanoseconds: published.wait, publishNanoseconds: published.duration,
                                        cleanupNanoseconds: tick() - cleanupStart, changedKeys: published.changes,
                                        logBytesBefore: saved.bytes, logBytesAtPublication: published.bytes,
                                        overlappingLogBytes: saved.bytes + published.bytes)
        progress(.published)
        return CompactionReport(capturedKeys: saved.live.count, checkpointBytes: checkpointBytes,
                                retiredSegments: saved.files.count, cleanupFailures: failures, metrics: metrics)
    }

    private func install(saved: CapturedLogs, output: FileRef, freshDelta: FileRef?, checkpointBytes: Int64,
                         checkpoint: inout Recovery, mayHavePublished: inout Bool,
                         check: () throws -> Void) throws -> PublishedLogs {
        let waiting = tick()
        writerLock.lock()
        defer { writerLock.unlock() }
        let start = tick()
        _ = try locked { try openFile() }
        try fault?(.compactionReady)
        try check()
        guard let changes = compactionChanges, manifest.generation < UInt64.max else {
            throw StoreError.invalidManifest
        }
        // Writers cannot change the index until this method returns. Readers continue on the old view.
        // The newly scanned dictionary is uniquely owned; merge only the touched delta keys.
        let current = locked { state.index }
        for key in changes { checkpoint.index[key] = current[key] }
        let replacementFiles: [FileRef]
        try output.checkPath()
        if let freshDelta {
            guard exclusiveRewrite, changes.isEmpty, files.count == saved.files.count,
                  state.sequence == saved.sequence else { throw StoreError.invalidManifest }
            // Both paths are new. A prepublication failure leaves every old segment authoritative.
            try freshDelta.checkPath()
            replacementFiles = [output, freshDelta]
        } else {
            guard !exclusiveRewrite, files.count > saved.files.count else { throw StoreError.invalidManifest }
            replacementFiles = [output] + files.dropFirst(saved.files.count)
            do {
                for delta in replacementFiles.dropFirst() { try delta.checkPath() }
            } catch {
                // A current segment no longer has the path through which recovery would open it.
                locked { poisoned = true }
                throw error
            }
        }
        let replacement = Manifest(generation: manifest.generation + 1, files: replacementFiles.map(\.name))
        let nextBytes = logBytes - saved.bytes + checkpointBytes + (freshDelta == nil ? 0 : Int64(JournalCodec.headerSize))
        let nextFrames = state.frameCount - saved.frames + checkpoint.frameCount
        try check()
        mayHavePublished = true
        do {
            try replacement.publish(directory, durability: durability)
            try fault?(.compactionReplaced)
        } catch {
            // Rename may already have taken effect. Reject all later operations before releasing the writer.
            locked { poisoned = true }
            throw error
        }
        locked {
            // The retired index travels back to the caller, so its destruction is outside the mutex.
            swap(&state.index, &checkpoint.index)
            files = replacementFiles
            manifest = replacement
            if let freshDelta {
                file = freshDelta
                state.validEnd = Int64(JournalCodec.headerSize)
                needsSync = false
                syncCount += 1
            }
            state.frameCount = nextFrames
            logBytes = nextBytes
            syncCount += 1
        }
        compactionChanges = nil
        exclusiveRewrite = false
        return PublishedLogs(wait: start - waiting, duration: tick() - start, changes: changes.count, bytes: nextBytes)
    }

    /// Removes only unreferenced Strata segment/temp names while holding the writer boundary.
    /// A successful open never silently deletes forensic evidence left by an interrupted operation.
    @discardableResult
    public func vacuumOrphans() throws -> [String] {
        writerLock.lock(); defer { writerLock.unlock() }
        _ = try locked { try openFile() }
        guard !compacting else { throw StoreError.compactionInProgress }
        let retained = Set(manifest.files)
        var removed: [String] = []
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) {
            let name = url.lastPathComponent
            let temporary = name.hasPrefix("manifest-") && name.hasSuffix(".tmp") &&
                UUID(uuidString: String(name.dropFirst(9).dropLast(4))) != nil
            guard (Manifest.validName(name) || temporary), !retained.contains(name) else { continue }
            let metadata = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard metadata.isRegularFile == true, metadata.isSymbolicLink != true else { continue }
            try FileRef(url).unlinkIfOwned()
            removed.append(name)
        }
        try syncDirectory(directory)
        return removed.sorted()
    }
}
