import Foundation

/// Shared strict line framing; bounds apply before collection/decoding, not after
/// constructing an attacker-sized split array. Used by app and Mac extraction.
nonisolated public enum AnnexDiagnosticsRecordCodec {
    public static let recordBytes = 32 * 1_024
    public static let chunkBytes = 512 * 1_024
    public static let decodedWorkBytes = 256 * 1_024 * 1_024
    public static func lines(_ data: Data, maximum: Int = 256, consume: (Data) throws -> Void) throws {
        guard data.count <= chunkBytes, data.last == 10 else { throw AnnexDiagnosticsFailure.corrupt }
        var start = data.startIndex, count = 0
        while start < data.endIndex {
            // `memchr`, because walking `Data` byte by byte took over half of an export.
            let offset = start - data.startIndex
            let length = data.withUnsafeBytes { bytes -> Int? in
                guard let line = bytes.baseAddress.map({ $0 + offset }) else { return nil }
                return memchr(line, 10, min(bytes.count - offset, recordBytes + 1)).map { line.distance(to: $0) }
            }
            guard let length, count < maximum, length > 0 else { throw AnnexDiagnosticsFailure.oversized }
            try consume(data[start..<(start + length)]); count += 1; start += length + 1
        }
    }
    private struct Version: Decodable { let v: UInt16 }
    public static func validate(_ value: AnnexDetailedPerformanceRecord) throws {
        guard value.schema == 3 else { throw AnnexDiagnosticsFailure.unsupportedSchema }
        guard value.unixMilliseconds >= 0, value.unixMilliseconds <= 253_402_300_799_999 else { throw AnnexDiagnosticsFailure.corrupt }
        switch value.payload {
        case .interval(let base): try AnnexDiagnosticsExportTransform.validate(base)
        case .stall(let stall):
            guard stall.startMilliseconds >= 0, stall.startMilliseconds <= 253_402_300_799_999,
                  stall.durationMilliseconds >= 100 else { throw AnnexDiagnosticsFailure.corrupt }
        case .resources(let resource): guard (-1...3).contains(resource.thermal) else { throw AnnexDiagnosticsFailure.corrupt }
        case .update(let update):
            guard update.projection.count >= 0, update.application.count >= 0,
                  update.projection.maxMicroseconds <= update.projection.totalMicroseconds,
                  update.application.maxMicroseconds <= update.application.totalMicroseconds,
                  (update.projectionObservation == .measured) == (update.projection.count > 0),
                  (update.applicationObservation == .measured) == (update.application.count > 0) else { throw AnnexDiagnosticsFailure.corrupt }
        case .overflow(let overflow):
            guard overflow.byKind.count == AnnexDetailedPerformanceRecord.LossKind.allCases.count else { throw AnnexDiagnosticsFailure.corrupt }
        default: break
        }
    }
    public static func decode(_ bytes: Data) throws -> AnnexDetailedPerformanceRecord {
        try decode(bytes, using: JSONDecoder())
    }
    static func decode(_ bytes: Data, using decoder: JSONDecoder) throws -> AnnexDetailedPerformanceRecord {
        guard bytes.count <= recordBytes else { throw AnnexDiagnosticsFailure.oversized }
        let value: AnnexDetailedPerformanceRecord
        do { value = try decoder.decode(AnnexDetailedPerformanceRecord.self, from: bytes) }
        catch {
            // Another version need not decode as this one, so ask what it is before calling it corrupt.
            guard let version = try? decoder.decode(Version.self, from: bytes), version.v != 3 else { throw AnnexDiagnosticsFailure.corrupt }
            throw AnnexDiagnosticsFailure.unsupportedSchema
        }
        try validate(value)
        return value
    }
    public static func records(_ plain: Data, header: AnnexDiagnosticsChunkCodec.Header) throws -> [AnnexDetailedPerformanceRecord] {
        guard header.kind == .stored, let generation = header.generation, let expectedBounds = header.bounds else { throw AnnexDiagnosticsFailure.corrupt }
        var records: [AnnexDetailedPerformanceRecord] = []; records.reserveCapacity(256)
        var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0)
        let decoder = JSONDecoder()
        try lines(plain) { line in
            guard UInt64(records.count) <= header.lastOrdinal - header.firstOrdinal else { throw AnnexDiagnosticsFailure.corrupt }
            let record = try decode(line, using: decoder)
            guard record.captureGeneration == generation else { throw AnnexDiagnosticsFailure.mixedGeneration }
            guard record.sequence == header.firstOrdinal + UInt64(records.count), record.sequence <= header.lastOrdinal else { throw AnnexDiagnosticsFailure.corrupt }
            bounds.include(record); records.append(record)
        }
        guard records.count == Int(header.lastOrdinal - header.firstOrdinal + 1),
              bounds.firstMilliseconds == expectedBounds.firstMilliseconds, bounds.lastMilliseconds == expectedBounds.lastMilliseconds else { throw AnnexDiagnosticsFailure.corrupt }
        return records
    }

}
