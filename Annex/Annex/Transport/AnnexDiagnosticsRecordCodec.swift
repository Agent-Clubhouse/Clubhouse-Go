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
        for index in data.indices {
            guard index - start <= recordBytes else { throw AnnexDiagnosticsFailure.oversized }
            if data[index] == 10 {
                guard count < maximum, index > start else { throw AnnexDiagnosticsFailure.oversized }
                try consume(data.subdata(in: start..<index)); count += 1; start = index + 1
            }
        }
    }
    public static func decode(_ bytes: Data) throws -> AnnexDetailedPerformanceRecord {
        guard bytes.count <= recordBytes else { throw AnnexDiagnosticsFailure.oversized }
        let value: AnnexDetailedPerformanceRecord
        do { value = try JSONDecoder().decode(AnnexDetailedPerformanceRecord.self, from: bytes) }
        catch { throw AnnexDiagnosticsFailure.corrupt }
        guard value.schema == 2 else { throw AnnexDiagnosticsFailure.unsupportedSchema }
        guard value.unixMilliseconds >= 0, value.unixMilliseconds <= 253_402_300_799_999 else { throw AnnexDiagnosticsFailure.corrupt }
        switch value.payload {
        case .interval(let base): try AnnexDiagnosticsExportTransform.validate(base)
        case .stall(let stall):
            guard stall.startMilliseconds >= 0, stall.startMilliseconds <= 253_402_300_799_999,
                  stall.durationMilliseconds >= 100 else { throw AnnexDiagnosticsFailure.corrupt }
        case .resources(let resource): guard (-1...3).contains(resource.thermal) else { throw AnnexDiagnosticsFailure.corrupt }
        default: break
        }
        return value
    }
}
