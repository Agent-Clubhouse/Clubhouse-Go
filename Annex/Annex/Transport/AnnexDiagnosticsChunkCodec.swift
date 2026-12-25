import Foundation
#if canImport(Compression)
import Compression
#endif
#if canImport(zlib)
import zlib
#endif

/// Strict fixed framing shared by persistence and the Mac helper. Private stored
/// headers contain generation/time bounds for metadata-only scans. Export headers
/// have no slots for those private fields, so they cannot reveal absolute clocks.
nonisolated public enum AnnexDiagnosticsChunkCodec {
    public static let maximumSegmentChunks = 4_096
    public enum Kind: Sendable, Equatable { case stored, exported }
    public struct Bounds: Sendable {
        public var firstMilliseconds: Int64
        public var lastMilliseconds: Int64
        public init(first: Int64, last: Int64) { firstMilliseconds = first; lastMilliseconds = last }
        public mutating func include(_ record: AnnexDetailedPerformanceRecord) {
            firstMilliseconds = min(firstMilliseconds, record.unixMilliseconds)
            lastMilliseconds = max(lastMilliseconds, record.unixMilliseconds)
            switch record.payload {
            case .stall(let stall): firstMilliseconds = min(firstMilliseconds, stall.startMilliseconds)
            case .interval(let interval): for stall in interval.stalls { firstMilliseconds = min(firstMilliseconds, stall.unixMilliseconds) }
            default: break
            }
        }
    }
    public struct Header: Sendable {
        public let kind: Kind
        public let compressed: Bool
        public let encodedBytes: Int
        public let decodedBytes: Int
        public let firstOrdinal: UInt64
        public let lastOrdinal: UInt64
        public let bounds: Bounds?
        public let generation: AnnexDiagnosticsCaptureGeneration?
        public let payloadOffset: UInt64
        public let endOffset: UInt64
    }
    private static func payload(_ plain: Data) -> (Data, UInt8) {
        #if canImport(zlib)
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY,
            zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return (plain, 0) }
        defer { deflateEnd(&stream) }
        // A result that cannot fit below the plain size is stored uncompressed.
        // This bounds the output allocation without trusting compressBound input.
        var compressed = Data(count: plain.count)
        let status = compressed.withUnsafeMutableBytes { destination in
            plain.withUnsafeBytes { source in
                stream.next_in = UnsafeMutablePointer(mutating: source.baseAddress!.assumingMemoryBound(to: UInt8.self))
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.baseAddress!.assumingMemoryBound(to: UInt8.self)
                stream.avail_out = uInt(destination.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        let count = Int(stream.total_out)
        if status == Z_STREAM_END, stream.avail_in == 0, count > 0, count < plain.count { compressed.count = count; return (compressed, 1) }
        #endif
        return (plain, 0)
    }
    private static func append(_ value: UInt64, bytes: Int, to data: inout Data) {
        for shift in stride(from: 0, to: bytes * 8, by: 8) { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
    }
    private static func encode(_ plain: Data, first: UInt64, last: UInt64, bounds: Bounds?, generation: AnnexDiagnosticsCaptureGeneration?) throws -> Data {
        guard !plain.isEmpty, plain.count <= AnnexDiagnosticsRecordCodec.chunkBytes, plain.last == 10 else { throw AnnexDiagnosticsFailure.oversized }
        let (encoded, flag) = payload(plain)
        let stored = generation != nil
        var result = Data(stored ? [68, 76, 71, 51, flag] : [68, 71, 69, 51, flag])
        append(UInt64(encoded.count), bytes: 4, to: &result); append(UInt64(plain.count), bytes: 4, to: &result)
        append(first, bytes: 8, to: &result); append(last, bytes: 8, to: &result)
        if let generation, let bounds {
            guard bounds.firstMilliseconds >= 0, bounds.lastMilliseconds >= bounds.firstMilliseconds,
                  bounds.lastMilliseconds <= 253_402_300_799_999 else { throw AnnexDiagnosticsFailure.corrupt }
            append(UInt64(bounds.firstMilliseconds), bytes: 8, to: &result)
            append(UInt64(bounds.lastMilliseconds), bytes: 8, to: &result)
            result.append(contentsOf: generation.opaqueBytes)
        }
        result.append(encoded); return result
    }
    public static func encodeStored(_ plain: Data, first: UInt64, last: UInt64, bounds: Bounds, generation: AnnexDiagnosticsCaptureGeneration) throws -> Data {
        try encode(plain, first: first, last: last, bounds: bounds, generation: generation)
    }
    static func encodeExport(_ plain: Data, first: UInt64, last: UInt64) throws -> Data {
        try encode(plain, first: first, last: last, bounds: nil, generation: nil)
    }
    /// A short final header/payload is uncommitted and ignored. Bad committed
    /// framing/length/version fails with a fixed category before any inflation.
    public static func header(handle: FileHandle, offset: UInt64, limit: UInt64, kind: Kind) throws -> Header? {
        let length: UInt64 = kind == .stored ? 61 : 29
        guard offset <= limit, limit - offset >= length else { return nil }
        try handle.seek(toOffset: offset)
        guard let bytes = try handle.read(upToCount: Int(length)), bytes.count == Int(length) else { return nil }
        let magic: [UInt8] = kind == .stored ? [68, 76, 71, 51] : [68, 71, 69, 51]
        guard Array(bytes.prefix(4)) == magic else { throw AnnexDiagnosticsFailure.unsupportedSchema }
        func number(_ position: Int, _ count: Int) -> UInt64 {
            (0..<count).reduce(0) { $0 | (UInt64(bytes[position + $1]) << (8 * $1)) }
        }
        let encoded = number(5, 4), decoded = number(9, 4), first = number(13, 8), last = number(21, 8)
        guard bytes[4] <= 1, encoded > 0, decoded > 0,
              encoded <= AnnexDiagnosticsRecordCodec.chunkBytes, decoded <= AnnexDiagnosticsRecordCodec.chunkBytes,
              last >= first, last - first < 256, kind != .stored || first > 0,
              bytes[4] != 0 || encoded == decoded else { throw AnnexDiagnosticsFailure.oversized }
        let payload = offset + length
        guard encoded <= limit - payload else { return nil }
        let bounds: Bounds?, generation: AnnexDiagnosticsCaptureGeneration?
        if kind == .stored {
            let minimum = number(29, 8), maximum = number(37, 8)
            guard minimum <= maximum, maximum <= 253_402_300_799_999 else { throw AnnexDiagnosticsFailure.corrupt }
            bounds = .init(first: Int64(minimum), last: Int64(maximum))
            generation = .init(opaqueBytes: Array(bytes[45..<61]))
        } else { bounds = nil; generation = nil }
        return Header(kind: kind, compressed: bytes[4] == 1, encodedBytes: Int(encoded), decodedBytes: Int(decoded),
            firstOrdinal: first, lastOrdinal: last, bounds: bounds, generation: generation,
            payloadOffset: payload, endOffset: payload + encoded)
    }
    public static func decode(_ header: Header, handle: FileHandle) throws -> Data {
        try handle.seek(toOffset: header.payloadOffset)
        guard let payload = try handle.read(upToCount: header.encodedBytes), payload.count == header.encodedBytes else { throw AnnexDiagnosticsFailure.corrupt }
        if !header.compressed { return payload }
        #if canImport(zlib)
        // libCompression may consume a suffix beyond the deflate end marker.
        // zlib exposes exact input/output counters; one guard byte distinguishes
        // an oversized expansion from a correctly sized, fully consumed stream.
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, zlibVersion(), Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw AnnexDiagnosticsFailure.corrupt }
        defer { inflateEnd(&stream) }
        var output = Data(count: header.decodedBytes + 1)
        let status = output.withUnsafeMutableBytes { destination in
            payload.withUnsafeBytes { source in
                stream.next_in = UnsafeMutablePointer(mutating: source.baseAddress!.assumingMemoryBound(to: UInt8.self))
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.baseAddress!.assumingMemoryBound(to: UInt8.self)
                stream.avail_out = uInt(destination.count)
                return inflate(&stream, Z_FINISH)
            }
        }
        guard UInt64(stream.total_out) <= UInt64(header.decodedBytes) else { throw AnnexDiagnosticsFailure.oversized }
        guard status == Z_STREAM_END, stream.avail_in == 0,
              UInt64(stream.total_out) == UInt64(header.decodedBytes) else { throw AnnexDiagnosticsFailure.corrupt }
        output.count = header.decodedBytes
        return output
        #else
        throw AnnexDiagnosticsFailure.unsupportedSchema
        #endif
    }
}
