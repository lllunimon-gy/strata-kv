import Foundation

enum Rewriter {
    static func write(source: FileRef, index: [String: Location], sequence: UInt64, to output: FileRef,
                      checkpoint: Bool = false, checkCancellation: () throws -> Void = {}) throws -> Recovery {
        try output.append(JournalCodec.fileHeader(baseSequence: sequence, checkpoint: checkpoint))
        var next = sequence
        var batch: [Mutation] = []
        var layout = CheckpointLayout()
        func emit() throws {
            guard !batch.isEmpty else { return }
            try checkCancellation()
            if !checkpoint {
                guard next < UInt64.max else { throw StoreError.invalidBatch }
                next += 1
            }
            let frame = try JournalCodec.encode(batch, sequence: next)
            try output.append(frame)
            batch.removeAll(keepingCapacity: true)
        }
        for key in index.keys.sorted() {
            guard let location = index[key] else { continue }
            if layout.append(key: key, valueLength: location.length) { try emit() }
            try checkCancellation()
            let data = try (location.source ?? source).read(at: location.offset, count: location.length)
            var mutation = Mutation.put(key, data)
            mutation.revision = location.revision
            mutation.expiration = location.expiration
            batch.append(mutation)
        }
        try emit()
        try output.sync()
        return try JournalCodec.scan(output)
    }
}
