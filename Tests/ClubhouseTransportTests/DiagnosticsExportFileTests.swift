import Foundation
import Testing
#if canImport(Compression)
import Compression
#endif
@testable import ClubhouseTransport

@Suite("Sanitized diagnostics artifact", .serialized)
struct DiagnosticsExportFileTests {
    @Test func sharedWriterDropsPrivateClocksGenerationsAndLabels() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("review.diagnostics")
        let privateTime: Int64 = 1_800_123_456_789
        let id = AnnexPerformanceRecord.ChatID.random()
        var base = AnnexPerformanceRecord(at: Date(timeIntervalSince1970: Double(privateTime) / 1_000), chat: id)
        var stall = AnnexPerformanceRecord.Stall(milliseconds: 150, screen: .chat)
        stall.unixMilliseconds = privateTime - 500; base.stalls = [stall]
        var deep = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: .random(), relativeMicroseconds: 1_000,
            payload: .interval(base), chat: id, screen: .chat)
        deep.unixMilliseconds = privateTime + 25; deep.sequence = 999_999
        let origin = privateTime - 500
        var transform = AnnexDiagnosticsExportTransform(origin: origin)
        var writer = try AnnexDiagnosticsExportFileWriter(file: file, header: .init(origin: origin, end: privateTime + 25))
        try writer.append(transform.transform(base)); try writer.append(transform.transform(deep))
        let statistics = try writer.finish()
        #expect(statistics.records == 2 && statistics.bytes < AnnexDetailedPerformanceLog.exportBytes)
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        var offset: UInt64 = 0, headers = 0, records: [AnnexDiagnosticsExportRecord] = []
        while let header = try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: offset, limit: UInt64(statistics.bytes), kind: .exported) {
            #expect(header.bounds.map { _ in false } ?? true)
            #expect(header.generation == nil)
            let plain = try AnnexDiagnosticsChunkCodec.decode(header, handle: handle)
            let text = String(decoding: plain, as: UTF8.self)
            for forbidden in ["uptimeMicroseconds", "unixMilliseconds", "captureGeneration", "receipt", String(privateTime)] {
                #expect(!text.contains(forbidden))
            }
            try AnnexDiagnosticsRecordCodec.lines(plain) { line in
                switch try JSONDecoder().decode(AnnexDiagnosticsExportLine.self, from: line) {
                case .header(let value):
                    headers += 1
                    #expect(value.schema == 3 && value.startMinuteMilliseconds == origin / 60_000 * 60_000)
                    #expect(value.retainedMilliseconds == 525)
                case .record(let value): records.append(value)
                }
            }
            offset = header.endOffset
        }
        #expect(headers == 1 && records.count == 2)
        #expect(records.map(\.sequence) == [1, 2])
        #expect(records.map(\.millisecondsSinceStart) == [500, 525])
        #expect(records[0].chat == records[1].chat)
        #expect(try JSONEncoder().encode(records[0].chat) != JSONEncoder().encode(id))
        guard case .interval(let value) = records[1].payload else { Issue.record("Wrong fixed payload case"); return }
        #expect(value.stalls.first?.millisecondsSinceStart == 0)
    }
    @Test func storedFramesCannotBeReadAsSanitizedArtifacts() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let generation = AnnexDiagnosticsCaptureGeneration.random()
        var record = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: generation, payload: .frames(.init()))
        record.sequence = 1
        var plain = try JSONEncoder().encode(record); plain.append(10)
        var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0); bounds.include(record)
        let frame = try AnnexDiagnosticsChunkCodec.encodeStored(plain, first: 1, last: 1, bounds: bounds, generation: generation)
        let file = directory.appendingPathComponent("stored.bin"); try frame.write(to: file)
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        #expect(throws: AnnexDiagnosticsFailure.unsupportedSchema) {
            try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: 0, limit: UInt64(frame.count), kind: .exported)
        }
        let header = try #require(try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: 0, limit: UInt64(frame.count), kind: .stored))
        let decoded = try AnnexDiagnosticsChunkCodec.decode(header, handle: handle)
        #expect(try AnnexDiagnosticsRecordCodec.records(decoded, header: header).count == 1)
    }
    @Test func revokedFenceCannotCreateAnArtifactAndCancellationDeletesTheFile() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("review.diagnostics")
        let scope = AnnexDiagnosticsCaptureFence()
        let token = scope.captureToken()
        scope.advance()
        #expect(throws: AnnexDiagnosticsFailure.cancelled) {
            try AnnexDiagnosticsExportFileWriter(file: file, header: .init(origin: 0, end: 1), fence: token)
        }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        var writer = try AnnexDiagnosticsExportFileWriter(file: file, header: .init(origin: 0, end: 1))
        try writer.cancel()
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
    @Test func cancellingThePreparationTaskRevokesPendingWritesAndDeletesItsArtifact() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("review.diagnostics")
        let started = AsyncStream<Void>.makeStream(), release = AsyncStream<Void>.makeStream()
        let preparation = Task.detached {
            defer { started.continuation.finish() }
            var writer = try AnnexDiagnosticsExportFileWriter(file: file, header: .init(origin: 0, end: 1))
            defer { try? writer.cancel() }
            started.continuation.yield(())
            for await _ in release.stream { break }
            var transform = AnnexDiagnosticsExportTransform(origin: 0)
            do {
                try writer.append(transform.transform(AnnexPerformanceRecord()))
                return false
            } catch { return error as? AnnexDiagnosticsFailure == .cancelled }
        }
        var readiness = started.stream.makeAsyncIterator()
        _ = await readiness.next()
        preparation.cancel(); release.continuation.yield(()); release.continuation.finish()
        #expect(try await preparation.value)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
    @Test func oversizedFramingAndArrayBombsFailBeforeUnboundedDecode() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var record = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: .random(), payload: .frames(.init()))
        record.sequence = 1
        var plain = try JSONEncoder().encode(record); plain.append(10)
        var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0); bounds.include(record)
        var frame = try AnnexDiagnosticsChunkCodec.encodeStored(plain, first: 1, last: 1, bounds: bounds, generation: record.captureGeneration)
        // Advertised decoded size, not compressed size. No inflation is attempted.
        for index in 9..<13 { frame[index] = 255 }
        let file = directory.appendingPathComponent("bomb.bin"); try frame.write(to: file)
        let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
        #expect(throws: AnnexDiagnosticsFailure.oversized) {
            try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: 0, limit: UInt64(frame.count), kind: .stored)
        }
        var base = AnnexPerformanceRecord(); base.events = Array(repeating: 0, count: 4_000)
        let oversized = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: .random(), payload: .interval(base))
        let encoded = try JSONEncoder().encode(oversized)
        #expect(throws: AnnexDiagnosticsFailure.corrupt) { try AnnexDiagnosticsRecordCodec.decode(encoded) }
        let tooMany = Data(String(repeating: "{}\n", count: 257).utf8)
        #expect(throws: AnnexDiagnosticsFailure.oversized) { try AnnexDiagnosticsRecordCodec.lines(tooMany) { _ in } }
    }
    @Test func linesKeepTheirBoundsInAnySliceOfData() throws {
        let longest = Data(repeating: 97, count: AnnexDiagnosticsRecordCodec.recordBytes)
        let whole = Data("skipped\n".utf8) + Data("a\n".utf8) + longest + Data("\nb\n".utf8)
        var lines: [Data] = []
        try AnnexDiagnosticsRecordCodec.lines(whole.dropFirst(8)) { lines.append($0) }
        #expect(lines == [Data("a".utf8), longest, Data("b".utf8)])
        for bad in [longest + Data("a\n".utf8), Data("a\n\n".utf8), Data("\n".utf8)] {
            #expect(throws: AnnexDiagnosticsFailure.oversized) { try AnnexDiagnosticsRecordCodec.lines(bad) { _ in } }
        }
        for bad in [Data(), Data("a".utf8)] {
            #expect(throws: AnnexDiagnosticsFailure.corrupt) { try AnnexDiagnosticsRecordCodec.lines(bad) { _ in } }
        }
    }
    @Test(arguments: [(#"{"v":4,"new":1}"#, AnnexDiagnosticsFailure.unsupportedSchema), (#"{"v":3}"#, .corrupt), (#"{"s":1}"#, .corrupt), ("no", .corrupt)])
    func aRecordThatDoesNotDecodeSaysWhetherItsVersionIsWhy(json: String, failure: AnnexDiagnosticsFailure) {
        #expect(throws: failure) { try AnnexDiagnosticsRecordCodec.decode(Data(json.utf8)) }
    }
    @Test func aRecordOfAnotherVersionIsRefusedEvenWhenItDecodes() throws {
        var record = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: .random(), payload: .frames(.init()))
        record.sequence = 1
        #expect(try AnnexDiagnosticsRecordCodec.decode(JSONEncoder().encode(record)).schema == 3)
        record.schema = 4
        let other = try JSONEncoder().encode(record)
        #expect(throws: AnnexDiagnosticsFailure.unsupportedSchema) { try AnnexDiagnosticsRecordCodec.decode(other) }
    }
    @Test func extraRecordsAtMaximumOrdinalAreRejectedBeforeArithmetic() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var record = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: .random(), payload: .frames(.init()))
        record.sequence = .max
        var plain = try JSONEncoder().encode(record); plain.append(10)
        plain.append(plain)
        var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0); bounds.include(record)
        let frame = try AnnexDiagnosticsChunkCodec.encodeStored(plain, first: .max, last: .max, bounds: bounds, generation: record.captureGeneration)
        let file = directory.appendingPathComponent("ordinal.bin"); try frame.write(to: file)
        let reader = try FileHandle(forReadingFrom: file); defer { try? reader.close() }
        let header = try #require(try AnnexDiagnosticsChunkCodec.header(handle: reader, offset: 0, limit: UInt64(frame.count), kind: .stored))
        #expect(throws: AnnexDiagnosticsFailure.corrupt) { try AnnexDiagnosticsRecordCodec.records(plain, header: header) }
    }
    @Test func compressedSuffixesAndLyingDecodedSizesAreRejected() throws {
        #if canImport(Compression)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var record = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: .random(), payload: .frames(.init()))
        record.sequence = 1
        var plain = try JSONEncoder().encode(record); plain.append(10)
        var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0); bounds.include(record)
        let valid = try AnnexDiagnosticsChunkCodec.encodeStored(plain, first: 1, last: 1, bounds: bounds, generation: record.captureGeneration)
        #expect(valid[4] == 1)
        func set(_ value: Int, at offset: Int, in bytes: inout Data) {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8)) }
        }
        func reject(_ bytes: Data, expected: AnnexDiagnosticsFailure) throws {
            let file = directory.appendingPathComponent(UUID().uuidString)
            try bytes.write(to: file)
            let reader = try FileHandle(forReadingFrom: file); defer { try? reader.close() }
            let header = try #require(try AnnexDiagnosticsChunkCodec.header(handle: reader, offset: 0, limit: UInt64(bytes.count), kind: .stored))
            #expect(throws: expected) { try AnnexDiagnosticsChunkCodec.decode(header, handle: reader) }
        }
        let suffixes: [[UInt8]] = [[0], [1], [255], [0, 0, 0], [68, 76, 71, 51]]
        for suffix in suffixes {
            var trailing = valid; trailing.append(contentsOf: suffix)
            set(trailing.count - 61, at: 5, in: &trailing)
            try reject(trailing, expected: .corrupt)
        }
        var concatenated = valid; concatenated.append(valid.dropFirst(61))
        set(concatenated.count - 61, at: 5, in: &concatenated)
        try reject(concatenated, expected: .corrupt)
        var tooSmall = valid; set(plain.count - 1, at: 9, in: &tooSmall)
        try reject(tooSmall, expected: .oversized)
        var tooLarge = valid; set(plain.count + 1, at: 9, in: &tooLarge)
        try reject(tooLarge, expected: .corrupt)
        // Every incomplete header/payload boundary remains uncommitted. It may
        // be discarded, but can never become a decoded/public record.
        for boundary in 0..<valid.count {
            let file = directory.appendingPathComponent(UUID().uuidString)
            try valid.prefix(boundary).write(to: file)
            let reader = try FileHandle(forReadingFrom: file); defer { try? reader.close() }
            let header = try AnnexDiagnosticsChunkCodec.header(handle: reader, offset: 0, limit: UInt64(boundary), kind: .stored)
            #expect(header == nil)
        }
        var shortDeclaration = valid; set(valid.count - 62, at: 5, in: &shortDeclaration)
        try reject(shortDeclaration, expected: .corrupt)
        var longDeclaration = valid; set(valid.count - 60, at: 5, in: &longDeclaration)
        let mismatchedFile = directory.appendingPathComponent(UUID().uuidString)
        try longDeclaration.write(to: mismatchedFile)
        let mismatchedReader = try FileHandle(forReadingFrom: mismatchedFile); defer { try? mismatchedReader.close() }
        #expect(try AnnexDiagnosticsChunkCodec.header(handle: mismatchedReader, offset: 0, limit: UInt64(longDeclaration.count), kind: .stored) == nil)
        var truncated = valid; truncated.removeLast()
        set(truncated.count - 61, at: 5, in: &truncated)
        try reject(truncated, expected: .corrupt)
        let expansion = Data(repeating: 32, count: AnnexDiagnosticsRecordCodec.chunkBytes + 64)
        var encoded = Data(count: expansion.count + 64)
        let count = encoded.withUnsafeMutableBytes { output in expansion.withUnsafeBytes { input in
            compression_encode_buffer(output.baseAddress!.assumingMemoryBound(to: UInt8.self), output.count,
                input.baseAddress!.assumingMemoryBound(to: UInt8.self), input.count, nil, COMPRESSION_ZLIB)
        } }
        #expect(count > 0); encoded.count = count
        var forged = valid.prefix(61); forged.append(encoded)
        set(count, at: 5, in: &forged); set(AnnexDiagnosticsRecordCodec.chunkBytes, at: 9, in: &forged)
        try reject(forged, expected: .oversized)
        #endif
    }
}
