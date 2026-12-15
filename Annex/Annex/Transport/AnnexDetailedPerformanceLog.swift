import Foundation
#if canImport(Compression)
import Compression
#endif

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
    private var exportLease: UUID?
    private var cleanedOrphans = false
    public init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalDetailedPerformance", isDirectory: true)
    }
    public func currentEpoch() -> UInt64 { epoch }
    private func file(_ index: Int) -> URL { directory.appendingPathComponent("timeline-\(index).bin") }
    private func protect(_ url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: AnnexPerformanceFilePolicy.protectionClass], ofItemAtPath: url.path)
        #endif
    }
    private func prepare() throws {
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
        loaded = true
    }
    /// Framed compressed batches: DLG2, flag byte (0=plain,1=raw deflate),
    /// UInt32LE compressed size, UInt32LE plain size, then payload. A complete frame
    /// commits a batch. All lengths are bounded before allocation/decompression.
    private static let chunkLimit = 512 * 1_024
    private func frame(_ plain: Data, first: UInt64, last: UInt64, exporting: Bool = false) -> Data {
        var payload = plain, flag: UInt8 = 0
        #if canImport(Compression)
        var compressed = Data(count: plain.count + 64)
        let count = compressed.withUnsafeMutableBytes { output in
            plain.withUnsafeBytes { input in
                compression_encode_buffer(output.baseAddress!.assumingMemoryBound(to: UInt8.self), output.count,
                    input.baseAddress!.assumingMemoryBound(to: UInt8.self), input.count, nil, COMPRESSION_ZLIB)
            }
        }
        if count > 0 && count < plain.count { compressed.count = count; payload = compressed; flag = 1 }
        #endif
        var result = Data(exporting ? [68, 71, 69, 51, flag] : [68, 76, 71, 50, flag])
        for value in [payload.count, plain.count] {
            let number = UInt32(value)
            for shift in stride(from: 0, to: 32, by: 8) { result.append(UInt8(truncatingIfNeeded: number >> shift)) }
        }
        for number in [first, last] {
            for shift in stride(from: 0, to: 64, by: 8) { result.append(UInt8(truncatingIfNeeded: number >> shift)) }
        }
        result.append(payload); return result
    }
    /// Header scanning does not inflate a segment at startup. Export inflates at
    /// most one <=512 KiB batch at a time and streams its sanitized records to disk.
    private func frames(_ url: URL, preflight: ((Int) throws -> Void)? = nil, consume: ((Data, UInt64, UInt64) throws -> Void)? = nil) throws -> (committed: Int, last: UInt64) {
        guard FileManager.default.fileExists(atPath: url.path) else { return (0, 0) }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= Self.segmentBytes else { return (0, 0) }
        let bytes = try Data(contentsOf: url)
        var offset = 0, lastSequence: UInt64 = 0
        while bytes.count - offset >= 29 {
            guard Array(bytes[offset..<(offset + 4)]) == [68, 76, 71, 50] else { break }
            let flag = bytes[offset + 4]
            func length(_ start: Int) -> Int {
                (0..<4).reduce(0) { $0 | (Int(bytes[offset + start + $1]) << (8 * $1)) }
            }
            func ordinal(_ start: Int) -> UInt64 {
                (0..<8).reduce(0) { $0 | (UInt64(bytes[offset + start + $1]) << (8 * $1)) }
            }
            let encoded = length(5), decoded = length(9), first = ordinal(13), last = ordinal(21)
            guard encoded > 0, encoded <= Self.chunkLimit, decoded > 0, decoded <= Self.chunkLimit,
                  flag <= 1, encoded <= bytes.count - offset - 29,
                  first > 0, last >= first, last - first < 256, first > lastSequence else { break }
            if let consume {
                try preflight?(decoded)
                let payload = bytes.subdata(in: (offset + 29)..<(offset + 29 + encoded))
                let plain: Data
                if flag == 0 { guard encoded == decoded else { break }; plain = payload }
                else {
                    #if canImport(Compression)
                    var output = Data(count: decoded)
                    let count = output.withUnsafeMutableBytes { destination in
                        payload.withUnsafeBytes { source in
                            compression_decode_buffer(destination.baseAddress!.assumingMemoryBound(to: UInt8.self), destination.count,
                                source.baseAddress!.assumingMemoryBound(to: UInt8.self), source.count, nil, COMPRESSION_ZLIB)
                        }
                    }
                    guard count == decoded else { break }; plain = output
                    #else
                    break
                    #endif
                }
                guard plain.last == 10 else { break }
                try consume(plain, first, last)
            }
            lastSequence = last; offset += 29 + encoded
        }
        return (offset, lastSequence)
    }
    private func repairTail(_ url: URL) throws -> Int {
        let committed = try frames(url).committed
        guard FileManager.default.fileExists(atPath: url.path) else { return 0 }
        let handle = try FileHandle(forUpdating: url); defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(committed)); return committed
    }
    public func append(_ records: [AnnexDetailedPerformanceRecord], epoch expected: UInt64) throws {
        guard expected == epoch, !records.isEmpty else { return }
        try prepare()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var plain = Data(), last = sequence
        for var record in records.prefix(256) {
            guard last < UInt64.max else { break }
            record.sequence = last + 1
            let line = try encoder.encode(record)
            guard line.count <= AnnexDiagnosticsRecordCodec.recordBytes else { throw AnnexDiagnosticsFailure.oversized }
            _ = try AnnexDiagnosticsRecordCodec.decode(line)
            if plain.count + line.count + 1 > Self.chunkLimit { break }
            plain.append(line); plain.append(10); last = record.sequence
        }
        guard !plain.isEmpty else { return }
        let chunk = frame(plain, first: sequence + 1, last: last)
        do {
            if size + chunk.count > Self.segmentBytes {
                segment = (segment + 1) % Self.segments
                try chunk.write(to: file(segment), options: AnnexPerformanceFilePolicy.writingOptions)
                try protect(file(segment)); size = chunk.count
            } else if FileManager.default.fileExists(atPath: file(segment).path) {
                let handle = try FileHandle(forWritingTo: file(segment)); defer { try? handle.close() }
                try handle.seekToEnd(); try handle.write(contentsOf: chunk); size += chunk.count
            } else {
                try chunk.write(to: file(segment), options: AnnexPerformanceFilePolicy.writingOptions)
                try protect(file(segment)); size = chunk.count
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
        guard exportLease == lease else { return }
        let url = directory.appendingPathComponent(Self.exportFilename)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
        exportLease = nil
    }
    /// One leased temporary artifact, no retained export/replacement pair. Both
    /// rings use one typed transform. The synchronous fence revokes in-flight IO.
    public func export(base: AnnexDiagnosticsBaseStorage.Snapshot,
                       fence: AnnexDiagnosticsCaptureFence.Token) throws -> Export {
        guard AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
        try prepare()
        guard exportLease == nil else { throw AnnexDiagnosticsFailure.exportBusy }
        var indices: [(index: Int, last: UInt64)] = []
        for index in 0..<Self.segments {
            let last = try frames(file(index)).last
            if last > 0 { indices.append((index, last)) }
        }
        indices.sort { $0.last < $1.last }
        var decodedWork = 0
        func preflight(_ bytes: Int) throws {
            guard AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
            guard decodedWork + bytes <= AnnexDiagnosticsRecordCodec.decodedWorkBytes else { throw AnnexDiagnosticsFailure.oversized }
            decodedWork += bytes
        }
        var origin = base.records.map(\.unixMilliseconds).min() ?? Int64.max
        var end = base.records.map(\.unixMilliseconds).max() ?? 0
        for value in base.records { for stall in value.stalls { origin = min(origin, stall.unixMilliseconds) } }
        for entry in indices {
            _ = try frames(file(entry.index), preflight: preflight) { plain, minimum, maximum in
                try AnnexDiagnosticsRecordCodec.lines(plain) { line in
                    let record = try AnnexDiagnosticsRecordCodec.decode(line)
                    guard record.captureGeneration == base.generation else { throw AnnexDiagnosticsFailure.mixedGeneration }
                    guard record.sequence >= minimum, record.sequence <= maximum else { throw AnnexDiagnosticsFailure.corrupt }
                    origin = min(origin, record.unixMilliseconds); end = max(end, record.unixMilliseconds)
                    switch record.payload {
                    case .stall(let stall): origin = min(origin, stall.startMilliseconds)
                    case .interval(let interval): for stall in interval.stalls { origin = min(origin, stall.unixMilliseconds) }
                    default: break
                    }
                }
            }
        }
        guard origin != Int64.max else { throw AnnexDiagnosticsFailure.noRecords }
        let url = directory.appendingPathComponent(Self.exportFilename), lease = UUID()
        try Data().write(to: url, options: AnnexPerformanceFilePolicy.writingOptions); try protect(url)
        let handle = try FileHandle(forWritingTo: url)
        var success = false, outputBytes = 0, count: UInt64 = 0
        defer { try? handle.close(); if !success { try? FileManager.default.removeItem(at: url) } }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var transform = AnnexDiagnosticsExportTransform(origin: origin)
        func write(_ data: Data, first: UInt64, last: UInt64) throws {
            guard AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
            let encoded = frame(data, first: first, last: last, exporting: true)
            guard outputBytes + encoded.count <= Self.exportBytes else { throw AnnexDiagnosticsFailure.oversized }
            try handle.write(contentsOf: encoded); outputBytes += encoded.count
        }
        var header = try encoder.encode(AnnexDiagnosticsExportLine.header(.init(origin: origin, end: end))); header.append(10)
        try write(header, first: 0, last: 0)
        // Base is small and already chronological; source categories make overlap
        // explicit. All records still carry the same shared relative timeline.
        for baseRecord in base.records {
            let record = try transform.transform(baseRecord)
            var line = try encoder.encode(AnnexDiagnosticsExportLine.record(record)); line.append(10)
            try write(line, first: record.sequence, last: record.sequence); count += 1
        }
        for entry in indices {
            _ = try frames(file(entry.index), preflight: preflight) { plain, _, _ in
                var sanitized = Data(), first: UInt64 = 0, last: UInt64 = 0
                func flush() throws { if !sanitized.isEmpty { try write(sanitized, first: first, last: last); sanitized = Data() } }
                try AnnexDiagnosticsRecordCodec.lines(plain) { line in
                    let stored = try AnnexDiagnosticsRecordCodec.decode(line)
                    guard stored.captureGeneration == base.generation else { throw AnnexDiagnosticsFailure.mixedGeneration }
                    let record = try transform.transform(stored)
                    var encoded = try encoder.encode(AnnexDiagnosticsExportLine.record(record)); encoded.append(10)
                    if sanitized.count + encoded.count > Self.chunkLimit { try flush() }
                    if sanitized.isEmpty { first = record.sequence }; last = record.sequence
                    sanitized.append(encoded); count += 1
                }
                try flush()
            }
        }
        try handle.close()
        guard AnnexDiagnosticsCaptureFence.isCurrent(fence) else { throw AnnexDiagnosticsFailure.cancelled }
        exportLease = lease; success = true
        return Export(lease: lease, file: url, records: count, retainedMilliseconds: UInt64(max(0, end - origin)))
    }
    public func clear() throws {
        epoch &+= 1; exportLease = nil
        for index in 0..<Self.segments where FileManager.default.fileExists(atPath: file(index).path) { try FileManager.default.removeItem(at: file(index)) }
        let exported = directory.appendingPathComponent(Self.exportFilename)
        if FileManager.default.fileExists(atPath: exported.path) { try FileManager.default.removeItem(at: exported) }
        let replacement = directory.appendingPathComponent("export.tmp")
        if FileManager.default.fileExists(atPath: replacement.path) { try FileManager.default.removeItem(at: replacement) }
        sequence = 0; segment = 0; size = 0; loaded = false
    }
}
