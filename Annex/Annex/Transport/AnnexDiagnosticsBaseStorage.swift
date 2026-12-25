import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Durable generation is in the first fixed ring segment, never a salt/identity
/// sidecar. Legacy generation-less records are deliberately not adopted.
nonisolated public enum AnnexDiagnosticsBaseStorage {
    public struct Header: Codable, Sendable {
        public enum Phase: String, Codable, Sendable { case ready, clearing }
        public let schema: UInt16
        public let phase: Phase
        public let generation: AnnexDiagnosticsCaptureGeneration
        public init(generation: AnnexDiagnosticsCaptureGeneration, phase: Phase = .ready) { schema = 2; self.generation = generation; self.phase = phase }
    }
    public enum Line: Codable, Sendable { case header(Header), record(AnnexPerformanceRecord) }
    public struct Snapshot: Sendable {
        public let generation: AnnexDiagnosticsCaptureGeneration
        public let records: [AnnexPerformanceRecord]
        public let decodedBytes: Int
        public let missingSegments: UInt16
    }
    public static func filename(_ index: Int) -> String { "performance-\(index).jsonl" }
    private static func readSegment(_ url: URL) throws -> Data {
        guard FileManager.default.fileExists(atPath: url.path) else { throw AnnexDiagnosticsFailure.unavailable }
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= AnnexPerformanceLog.segmentBytes else { throw AnnexDiagnosticsFailure.oversized }
            return try Data(contentsOf: url)
        } catch let failure as AnnexDiagnosticsFailure { throw failure }
        catch { throw AnnexDiagnosticsFailure.unavailable }
    }
    private static func parseHeader(_ bytes: Data, using decoder: JSONDecoder) throws -> (header: Header, bodyStart: Data.Index) {
        guard let end = bytes.firstIndex(of: 10) else { throw AnnexDiagnosticsFailure.corrupt }
        guard end - bytes.startIndex <= 32 * 1_024 else { throw AnnexDiagnosticsFailure.oversized }
        let line: Line
        do { line = try decoder.decode(Line.self, from: bytes[bytes.startIndex..<end]) }
        catch { throw AnnexDiagnosticsFailure.corrupt }
        guard case .header(let header) = line else { throw AnnexDiagnosticsFailure.corrupt }
        guard header.schema == 2 else { throw AnnexDiagnosticsFailure.unsupportedSchema }
        return (header, bytes.index(after: end))
    }
    static func header(_ url: URL) throws -> Header {
        try parseHeader(readSegment(url), using: JSONDecoder()).header
    }
    static func encodedHeader(_ generation: AnnexDiagnosticsCaptureGeneration, phase: Header.Phase = .ready) throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        var bytes = try encoder.encode(Line.header(Header(generation: generation, phase: phase))); bytes.append(10); return bytes
    }
    /// Atomic rename plus file+directory synchronization precedes every destructive
    /// Clear step, so a process death cannot make an old generation current again.
    static func commitHeader(_ generation: AnnexDiagnosticsCaptureGeneration, directory: URL, phase: Header.Phase = .ready) throws {
        try AnnexPerformanceFilePolicy.checkIOThread()
        let url = directory.appendingPathComponent(filename(0))
        try encodedHeader(generation, phase: phase).write(to: url, options: AnnexPerformanceFilePolicy.writingOptions)
        #if os(iOS)
        try FileManager.default.setAttributes([.protectionKey: AnnexPerformanceFilePolicy.protectionClass], ofItemAtPath: url.path)
        #endif
        let handle = try FileHandle(forWritingTo: url); defer { try? handle.close() }
        try handle.synchronize()
        try synchronizeDirectory(directory)
    }
    static func synchronizeDirectory(_ directory: URL) throws {
        try AnnexPerformanceFilePolicy.checkIOThread()
        #if canImport(Darwin)
        let descriptor = open(directory.path, O_RDONLY)
        guard descriptor >= 0 else { throw AnnexDiagnosticsFailure.unavailable }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else { throw AnnexDiagnosticsFailure.unavailable }
        #endif
    }
    /// Read-only and strictly fixed basenames: also used by the Mac export tool.
    public static func snapshot(directory: URL) throws -> Snapshot {
        let decoder = JSONDecoder()
        let firstBytes = try readSegment(directory.appendingPathComponent(filename(0)))
        let authority = try parseHeader(firstBytes, using: decoder).header
        guard authority.phase == .ready else { throw AnnexDiagnosticsFailure.cancelled }
        let generation = authority.generation
        var records: [AnnexPerformanceRecord] = [], decodedBytes = 0
        var missingSegments: UInt16 = 0
        for index in 0..<AnnexPerformanceLog.segments {
            let bytes: Data
            if index == 0 {
                bytes = firstBytes
            } else {
                let url = directory.appendingPathComponent(filename(index))
                guard FileManager.default.fileExists(atPath: url.path) else { missingSegments |= 1 << index; continue }
                bytes = try readSegment(url)
            }
            let parsed = try parseHeader(bytes, using: decoder)
            guard parsed.header.phase == .ready else { throw AnnexDiagnosticsFailure.cancelled }
            guard parsed.header.generation == generation else { throw AnnexDiagnosticsFailure.mixedGeneration }
            guard let end = bytes.lastIndex(of: 10) else { throw AnnexDiagnosticsFailure.corrupt }
            // Include complete base JSON in the shared export work budget.
            decodedBytes += end + 1
            var cursor = parsed.bodyStart
            while cursor <= end {
                let nextNewline = bytes[cursor...end].firstIndex(of: 10) ?? end
                if nextNewline > cursor {
                    guard nextNewline - cursor <= 32 * 1_024 else { throw AnnexDiagnosticsFailure.oversized }
                    let decoded: Line
                    do { decoded = try decoder.decode(Line.self, from: bytes[cursor..<nextNewline]) } catch { throw AnnexDiagnosticsFailure.corrupt }
                    guard case .record(let value) = decoded else { throw AnnexDiagnosticsFailure.corrupt }
                    try AnnexDiagnosticsExportTransform.validate(value); records.append(value)
                }
                cursor = bytes.index(after: nextNewline)
            }
        }
        return .init(generation: generation, records: records.sorted { $0.unixMilliseconds < $1.unixMilliseconds }, decodedBytes: decodedBytes, missingSegments: missingSegments)
    }
}
