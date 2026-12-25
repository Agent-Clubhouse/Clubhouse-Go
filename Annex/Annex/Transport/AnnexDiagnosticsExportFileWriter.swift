import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Writes only the separate sanitized export schema. There is deliberately no
/// public append(Data), append(storedRecord), or copy-compressed-chunk operation.
/// The owner invokes this off main and owns cancellation/lease publication.
nonisolated public struct AnnexDiagnosticsExportFileWriter {
    public struct Statistics: Sendable { public let records: UInt64; public let bytes: Int }
    private let file: URL
    private let fence: AnnexDiagnosticsCaptureFence.Token?
    private let encoder: JSONEncoder
    private var handle: FileHandle?
    private var pending = Data()
    private var first: UInt64 = 0
    private var last: UInt64 = 0
    private var frameRecords = 0
    private var records: UInt64 = 0
    private var bytes = 0
    public init(file: URL, header: AnnexDiagnosticsExportHeader, fence: AnnexDiagnosticsCaptureFence.Token? = nil) throws {
        self.file = file; self.fence = fence
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        self.encoder = encoder
        try AnnexPerformanceFilePolicy.checkIOThread()
        try checkFence()
        #if canImport(Darwin)
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { throw AnnexDiagnosticsFailure.exportBusy }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        #else
        guard !FileManager.default.fileExists(atPath: file.path), FileManager.default.createFile(atPath: file.path, contents: nil,
            attributes: [.posixPermissions: 0o600]) else { throw AnnexDiagnosticsFailure.exportBusy }
        handle = try FileHandle(forWritingTo: file)
        #endif
        var success = false
        defer { if !success { try? handle?.close(); try? FileManager.default.removeItem(at: file) } }
        #if os(iOS)
        // Empty file creation contains no data; explicitly protect it before the
        // first header/payload write, without a second replacement artifact.
        try FileManager.default.setAttributes([.protectionKey: AnnexPerformanceFilePolicy.protectionClass], ofItemAtPath: file.path)
        #endif
        pending.reserveCapacity(AnnexDiagnosticsRecordCodec.chunkBytes)
        var line = try encoder.encode(AnnexDiagnosticsExportLine.header(header)); line.append(10)
        try write(line, first: 0, last: 0)
        success = true
    }
    private func checkFence() throws {
        guard !Task.isCancelled else { throw AnnexDiagnosticsFailure.cancelled }
        if let fence, !AnnexDiagnosticsCaptureFence.isCurrent(fence) { throw AnnexDiagnosticsFailure.cancelled }
    }
    private mutating func write(_ plain: Data, first: UInt64, last: UInt64) throws {
        try AnnexPerformanceFilePolicy.checkIOThread()
        try checkFence()
        guard let handle else { throw AnnexDiagnosticsFailure.cancelled }
        let chunk = try AnnexDiagnosticsChunkCodec.encodeExport(plain, first: first, last: last)
        guard bytes + chunk.count <= AnnexDetailedPerformanceLog.exportBytes else { throw AnnexDiagnosticsFailure.oversized }
        try handle.write(contentsOf: chunk); bytes += chunk.count
    }
    public mutating func append(_ record: AnnexDiagnosticsExportRecord) throws {
        try checkFence()
        guard records < UInt64.max, record.sequence == records + 1 else { throw AnnexDiagnosticsFailure.corrupt }
        var line = try encoder.encode(AnnexDiagnosticsExportLine.record(record)); line.append(10)
        guard line.count <= AnnexDiagnosticsRecordCodec.recordBytes else { throw AnnexDiagnosticsFailure.oversized }
        if frameRecords >= 256 || pending.count + line.count > AnnexDiagnosticsRecordCodec.chunkBytes { try flush() }
        if pending.isEmpty { first = record.sequence }
        last = record.sequence; pending.append(line); frameRecords += 1; records += 1
    }
    public mutating func flush() throws {
        guard !pending.isEmpty else { return }
        try write(pending, first: first, last: last)
        pending.removeAll(keepingCapacity: true); frameRecords = 0
    }
    public mutating func finish() throws -> Statistics {
        try AnnexPerformanceFilePolicy.checkIOThread()
        try checkFence(); try flush()
        try handle?.synchronize(); try handle?.close(); handle = nil
        try checkFence()
        return .init(records: records, bytes: bytes)
    }
    public mutating func cancel() throws {
        try AnnexPerformanceFilePolicy.checkIOThread()
        try? handle?.close(); handle = nil; pending = Data()
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }
}
