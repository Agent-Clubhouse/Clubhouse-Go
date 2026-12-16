import Foundation

/// Serial, local-only persistence. Ring and reviewed export are independently
/// bounded; no background lease, network sink or automatic attachment exists.
public actor AnnexDetailedPerformanceLog {
    public static let shared = AnnexDetailedPerformanceLog()
    public static let segmentBytes = 2 * 1_024 * 1_024
    public static let segments = 8
    public static let exportBytes = 32 * 1_024 * 1_024
    public static let exportFilename = "export.diagnostics"
    private let directory: URL
    private var loaded = false
    private var segment = 0
    private var sequence: UInt64 = 0
    private var epoch: UInt64 = 0
    private var size = 0
    private var chunkCount = 0
    private var exportLease: UUID?
    private var cleanedOrphans = false
    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalDetailedPerformance", isDirectory: true)
    }
    public func currentEpoch() -> UInt64 { epoch }
    public func hasStoredSegments() throws -> Bool {
        try AnnexPerformanceFilePolicy.checkIOThread()
        return (0..<Self.segments).contains { FileManager.default.fileExists(atPath: file($0).path) }
    }
    private func file(_ index: Int) -> URL { directory.appendingPathComponent("timeline-\(index).bin") }
    private func protect(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: AnnexPerformanceFilePolicy.protectionClass], ofItemAtPath: url.path)
        #endif
    }
    private func prepare() throws {
        try AnnexPerformanceFilePolicy.checkIOThread()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        var url = directory; try url.setResourceValues(values); try protect(directory)
        for index in 0..<Self.segments where FileManager.default.fileExists(atPath: file(index).path) { try protect(file(index)) }
        let exported = directory.appendingPathComponent(Self.exportFilename)
        if !cleanedOrphans {
            if FileManager.default.fileExists(atPath: exported.path) { try FileManager.default.removeItem(at: exported) }
            let old = directory.appendingPathComponent("export.tmp")
            if FileManager.default.fileExists(atPath: old.path) { try FileManager.default.removeItem(at: old) }
            cleanedOrphans = true
        }
        if FileManager.default.fileExists(atPath: exported.path) { try protect(exported) }
        guard !loaded else { return }
        for index in 0..<Self.segments {
            let last = try frames(file(index)).last
            if last > sequence { sequence = last; segment = index }
        }
        size = try repairTail(file(segment))
        chunkCount = try frames(file(segment)).chunks
        loaded = true
    }
    private static let chunkLimit = AnnexDiagnosticsRecordCodec.chunkBytes
    private struct Metadata {
        var committed = 0
        var chunks = 0
        var last: UInt64 = 0
        var decodedBytes = 0
        var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0)
        var generation: AnnexDiagnosticsCaptureGeneration?
    }
    /// Metadata scans never inflate. Export consumes one typed <=512KiB batch at
    /// a time, with one overall decoded-work budget and no whole-ring allocation.
    private func frames(_ url: URL, preflight: ((Int) throws -> Void)? = nil,
                        consume: (([AnnexDetailedPerformanceRecord], UInt64, UInt64) throws -> Void)? = nil) throws -> Metadata {
        guard FileManager.default.fileExists(atPath: url.path) else { return Metadata() }
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.intValue ?? Int.max
        guard attributes[.type] as? FileAttributeType == .typeRegular, size <= Self.segmentBytes else { throw AnnexDiagnosticsFailure.oversized }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var info = Metadata(), offset: UInt64 = 0, chunks = 0
        while let header = try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: offset, limit: UInt64(size), kind: .stored) {
            guard header.firstOrdinal > info.last, chunks < AnnexDiagnosticsChunkCodec.maximumSegmentChunks else { throw AnnexDiagnosticsFailure.corrupt }
            if let known = info.generation, known != header.generation { throw AnnexDiagnosticsFailure.mixedGeneration }
            info.generation = header.generation
            if let bounds = header.bounds {
                info.bounds.firstMilliseconds = min(info.bounds.firstMilliseconds, bounds.firstMilliseconds)
                info.bounds.lastMilliseconds = max(info.bounds.lastMilliseconds, bounds.lastMilliseconds)
            }
            info.decodedBytes += header.decodedBytes
            if let consume {
                try preflight?(header.decodedBytes)
                try autoreleasepool {
                    let plain = try AnnexDiagnosticsChunkCodec.decode(header, handle: handle)
                    let records = try AnnexDiagnosticsRecordCodec.records(plain, header: header)
                    try consume(records, header.firstOrdinal, header.lastOrdinal)
                }
            }
            offset = header.endOffset; info.committed = Int(offset); info.last = header.lastOrdinal; chunks += 1
        }
        info.chunks = chunks
        return info
    }
    private func repairTail(_ url: URL) throws -> Int {
        let committed = try frames(url).committed
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let handle = try FileHandle(forUpdating: url); defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(committed)); return committed
    }
    public func append(_ records: [AnnexDetailedPerformanceRecord], epoch expected: UInt64) throws {
        guard expected == epoch, !records.isEmpty else { return }
        guard records.count <= 256 else { throw AnnexDiagnosticsFailure.oversized }
        try prepare()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard sequence < UInt64.max else { throw AnnexDiagnosticsFailure.oversized }
        var plain = Data(), first = sequence + 1, last = sequence
        var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0)
        var generation: AnnexDiagnosticsCaptureGeneration?
        for var record in records {
            guard last < UInt64.max else { throw AnnexDiagnosticsFailure.oversized }
            record.sequence = last + 1
            let line = try encoder.encode(record)
            guard line.count <= AnnexDiagnosticsRecordCodec.recordBytes else { throw AnnexDiagnosticsFailure.oversized }
            _ = try AnnexDiagnosticsRecordCodec.decode(line)
            if let generation, generation != record.captureGeneration { throw AnnexDiagnosticsFailure.mixedGeneration }
            generation = record.captureGeneration
            if plain.count + line.count + 1 > Self.chunkLimit, !plain.isEmpty {
                try appendChunk(plain, first: first, last: last, bounds: bounds, generation: record.captureGeneration)
                plain.removeAll(keepingCapacity: true); first = last + 1
                bounds = .init(first: .max, last: 0)
            }
            plain.append(line); plain.append(10); last = record.sequence; bounds.include(record)
        }
        if let generation, !plain.isEmpty { try appendChunk(plain, first: first, last: last, bounds: bounds, generation: generation) }
    }
    private func appendChunk(_ plain: Data, first: UInt64, last: UInt64,
                             bounds: AnnexDiagnosticsChunkCodec.Bounds, generation: AnnexDiagnosticsCaptureGeneration) throws {
        let chunk = try AnnexDiagnosticsChunkCodec.encodeStored(plain, first: first, last: last, bounds: bounds, generation: generation)
        do {
            if size + chunk.count > Self.segmentBytes || chunkCount >= AnnexDiagnosticsChunkCodec.maximumSegmentChunks {
                segment = (segment + 1) % Self.segments
                try chunk.write(to: file(segment), options: AnnexPerformanceFilePolicy.writingOptions)
                try protect(file(segment)); size = chunk.count; chunkCount = 1
            } else if FileManager.default.fileExists(atPath: file(segment).path) {
                let handle = try FileHandle(forWritingTo: file(segment)); defer { try? handle.close() }
                try handle.seekToEnd(); try handle.write(contentsOf: chunk); size += chunk.count; chunkCount += 1
            } else {
                try chunk.write(to: file(segment), options: AnnexPerformanceFilePolicy.writingOptions)
                try protect(file(segment)); size = chunk.count; chunkCount = 1
            }
            sequence = last
        } catch { loaded = false; throw error }
    }
    public struct Export: Sendable {
        public let lease: UUID
        public let file: URL
        public let records: UInt64
        public let retainedMilliseconds: UInt64
    }
    public func release(_ lease: UUID) throws {
        try AnnexPerformanceFilePolicy.checkIOThread()
        guard exportLease == lease else { return }
        let url = directory.appendingPathComponent(Self.exportFilename)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        exportLease = nil
    }
    /// One leased temporary artifact, no retained export/replacement pair. Both
    /// rings use one typed transform. The synchronous fence revokes in-flight IO.
    public func export(base: AnnexDiagnosticsBaseStorage.Snapshot,
                       fence: AnnexDiagnosticsCaptureFence.Token) throws -> Export {
        guard !Task.isCancelled, AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
        try prepare()
        guard exportLease == nil else { throw AnnexDiagnosticsFailure.exportBusy }
        var indices: [(index: Int, last: UInt64)] = []
        var missingSegments = base.missingSegments
        for index in 0..<Self.segments {
            if !FileManager.default.fileExists(atPath: file(index).path) { missingSegments |= 1 << (index + 4) }
            let last = try frames(file(index)).last
            if last > 0 { indices.append((index, last)) }
        }
        indices.sort { $0.last < $1.last }
        var decodedWork = base.decodedBytes
        func preflight(_ bytes: Int) throws {
            guard !Task.isCancelled, AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
            guard decodedWork + bytes <= AnnexDiagnosticsRecordCodec.decodedWorkBytes else { throw AnnexDiagnosticsFailure.oversized }
            decodedWork += bytes
        }
        var origin = base.records.map(\.unixMilliseconds).min() ?? Int64.max
        var end = base.records.map(\.unixMilliseconds).max() ?? 0
        for value in base.records { for stall in value.stalls { origin = min(origin, stall.unixMilliseconds) } }
        var totalDecoded = base.decodedBytes
        for entry in indices {
            let info = try frames(file(entry.index))
            guard info.generation == base.generation else { throw AnnexDiagnosticsFailure.mixedGeneration }
            origin = min(origin, info.bounds.firstMilliseconds); end = max(end, info.bounds.lastMilliseconds)
            totalDecoded += info.decodedBytes
            guard totalDecoded <= AnnexDiagnosticsRecordCodec.decodedWorkBytes else { throw AnnexDiagnosticsFailure.oversized }
        }
        guard origin != Int64.max else { throw AnnexDiagnosticsFailure.noRecords }
        let url = directory.appendingPathComponent(Self.exportFilename), lease = UUID()
        var writer = try AnnexDiagnosticsExportFileWriter(file: url,
            header: .init(origin: origin, end: end, missingSegments: missingSegments), fence: fence)
        var success = false
        defer { if !success { try? writer.cancel() } }
        var transform = AnnexDiagnosticsExportTransform(origin: origin)
        for record in base.records { try writer.append(transform.transform(record)) }
        for entry in indices {
            _ = try frames(file(entry.index), preflight: preflight) { records, _, _ in
                for stored in records {
                    guard stored.captureGeneration == base.generation else { throw AnnexDiagnosticsFailure.mixedGeneration }
                    try writer.append(transform.transform(stored))
                }
            }
        }
        let statistics = try writer.finish()
        guard !Task.isCancelled, AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
        exportLease = lease; success = true
        return Export(lease: lease, file: url, records: statistics.records, retainedMilliseconds: UInt64(max(0, end - origin)))
    }
    /// Called once per process even when detailed capture is disabled. A previous
    /// process cannot hold a live app-owned export lease after restart.
    public func cleanupOrphanedExports() throws {
        try AnnexPerformanceFilePolicy.checkIOThread()
        guard !cleanedOrphans else { return }
        for name in [Self.exportFilename, "export.tmp"] {
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        }
        cleanedOrphans = true
    }
    public func clear() throws {
        try AnnexPerformanceFilePolicy.checkIOThread()
        epoch &+= 1; exportLease = nil
        for index in 0..<Self.segments where FileManager.default.fileExists(atPath: file(index).path) { try FileManager.default.removeItem(at: file(index)) }
        let exported = directory.appendingPathComponent(Self.exportFilename)
        if FileManager.default.fileExists(atPath: exported.path) { try FileManager.default.removeItem(at: exported) }
        let replacement = directory.appendingPathComponent("export.tmp")
        if FileManager.default.fileExists(atPath: replacement.path) { try FileManager.default.removeItem(at: replacement) }
        if FileManager.default.fileExists(atPath: directory.path) { try AnnexDiagnosticsBaseStorage.synchronizeDirectory(directory) }
        sequence = 0; segment = 0; size = 0; chunkCount = 0; loaded = false
    }
}
