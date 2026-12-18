import Foundation
import CryptoKit
import ClubhouseTransport
import Darwin

/// Internal bounded copy protocol. The public Python script owns selection,
/// physical-device authorization, private staging, cancellation and publication.
/// This executable reads only fixed local segment names, never a device or salt.
private struct Command: Decodable {
    enum Phase: String, Decodable { case scan, transform, validate, finishScan = "finish_scan", finishTransform = "finish_transform", finishValidate = "finish_validate", commit }
    let phase: Phase
    let family: Int
    let index: Int
    let present: Bool
}
private struct Reply: Encodable {
    enum Status: String, Encodable { case ok, failed }
    let status: Status
    let failure: AnnexDiagnosticsFailure?
    var peakResidentBytes: UInt64? = nil
}
private struct Segment {
    var present = false
    var prefix = 0
    var digest = Data()
}
private struct Session {
    let raw: URL
    let output: URL
    private var phase = Command.Phase.scan
    private var step = 0
    private var segments = Array(repeating: Segment(), count: 12)
    private var generation: AnnexDiagnosticsCaptureGeneration?
    private var origin: Int64 = .max
    private var end: Int64 = 0
    private var decodedWork = 0
    private var missing: UInt16 = 0
    private var transform: AnnexDiagnosticsExportTransform?
    private var writer: AnnexDiagnosticsExportFileWriter?

    init(raw: URL, output: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: raw.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              output.standardizedFileURL == raw.deletingLastPathComponent().appendingPathComponent("review.diagnostics").standardizedFileURL else { throw AnnexDiagnosticsFailure.unavailable }
        self.raw = raw; self.output = output
    }
    private func slot(_ command: Command) throws -> Int {
        guard command.family == 0 && (0..<4).contains(command.index)
                || command.family == 1 && (0..<8).contains(command.index) else { throw AnnexDiagnosticsFailure.corrupt }
        return command.family == 0 ? command.index : 4 + command.index
    }
    private func url(_ command: Command) -> URL {
        raw.appendingPathComponent(command.family == 0
            ? AnnexDiagnosticsBaseStorage.filename(command.index) : "timeline-\(command.index).bin")
    }
    private func bytes(_ command: Command) throws -> Data {
        let file = url(command), attributes = try FileManager.default.attributesOfItem(atPath: file.path)
        let maximum = command.family == 0 ? AnnexPerformanceLog.segmentBytes : AnnexDetailedPerformanceLog.segmentBytes
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              (attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
              (attributes[.size] as? NSNumber)?.intValue ?? Int.max <= maximum else { throw AnnexDiagnosticsFailure.oversized }
        return try Data(contentsOf: file)
    }
    private mutating func include(_ value: AnnexPerformanceRecord) {
        origin = min(origin, value.unixMilliseconds); end = max(end, value.unixMilliseconds)
        for stall in value.stalls { origin = min(origin, stall.unixMilliseconds) }
    }
    private mutating func append(_ value: AnnexPerformanceRecord) throws {
        guard transform != nil, writer != nil else { throw AnnexDiagnosticsFailure.corrupt }
        let record = try transform!.transform(value)
        try writer!.append(record)
    }
    private mutating func append(_ value: AnnexDetailedPerformanceRecord) throws {
        guard transform != nil, writer != nil else { throw AnnexDiagnosticsFailure.corrupt }
        let record = try transform!.transform(value)
        try writer!.append(record)
    }
    private mutating func base(_ data: Data, command: Command, scanning: Bool) throws -> Int {
        guard let boundary = data.lastIndex(of: 10) else { throw AnnexDiagnosticsFailure.corrupt }
        let plain = data.prefix(through: boundary)
        guard decodedWork + plain.count <= AnnexDiagnosticsRecordCodec.decodedWorkBytes else { throw AnnexDiagnosticsFailure.oversized }
        decodedWork += plain.count
        var first = true
        try AnnexDiagnosticsRecordCodec.lines(plain, maximum: 2_048) { line in
            let decoded: AnnexDiagnosticsBaseStorage.Line
            do { decoded = try JSONDecoder().decode(AnnexDiagnosticsBaseStorage.Line.self, from: line) }
            catch { throw AnnexDiagnosticsFailure.corrupt }
            if first {
                guard case .header(let header) = decoded else { throw AnnexDiagnosticsFailure.corrupt }
                guard header.schema == 2 else { throw AnnexDiagnosticsFailure.unsupportedSchema }
                guard header.phase == .ready else { throw AnnexDiagnosticsFailure.cancelled }
                if command.index == 0 && scanning { generation = header.generation }
                guard header.generation == generation else { throw AnnexDiagnosticsFailure.mixedGeneration }
                first = false
            } else {
                guard case .record(let record) = decoded else { throw AnnexDiagnosticsFailure.corrupt }
                try AnnexDiagnosticsExportTransform.validate(record)
                if scanning { include(record) } else { try append(record) }
            }
        }
        return boundary + 1
    }
    private mutating func detailed(_ command: Command, limit: Int, scanning: Bool) throws -> Int {
        let handle = try FileHandle(forReadingFrom: url(command)); defer { try? handle.close() }
        var offset: UInt64 = 0, previous: UInt64 = 0, chunks = 0
        while let header = try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: offset, limit: UInt64(limit), kind: .stored) {
            guard chunks < AnnexDiagnosticsChunkCodec.maximumSegmentChunks, header.firstOrdinal > previous else { throw AnnexDiagnosticsFailure.corrupt }
            guard header.generation == generation else { throw AnnexDiagnosticsFailure.mixedGeneration }
            if scanning {
                guard let bounds = header.bounds else { throw AnnexDiagnosticsFailure.corrupt }
                origin = min(origin, bounds.firstMilliseconds); end = max(end, bounds.lastMilliseconds)
            } else {
                guard decodedWork + header.decodedBytes <= AnnexDiagnosticsRecordCodec.decodedWorkBytes else { throw AnnexDiagnosticsFailure.oversized }
                decodedWork += header.decodedBytes
                try autoreleasepool {
                    let data = try AnnexDiagnosticsChunkCodec.decode(header, handle: handle)
                    for record in try AnnexDiagnosticsRecordCodec.records(data, header: header) { try append(record) }
                }
            }
            offset = header.endOffset; previous = header.lastOrdinal; chunks += 1
        }
        return Int(offset)
    }
    private mutating func segment(_ command: Command) throws {
        let index = try slot(command)
        let expected = phase == .validate ? (step == 11 ? 0 : step + 1) : step
        guard step < 12, index == expected else { throw AnnexDiagnosticsFailure.corrupt }
        defer { step += 1 }
        if !command.present {
            guard index != 0, !FileManager.default.fileExists(atPath: url(command).path) else { throw AnnexDiagnosticsFailure.unavailable }
            if phase == .scan { missing |= 1 << index }
            else if segments[index].present { throw AnnexDiagnosticsFailure.changedDuringRead }
            return
        }
        let data = try bytes(command)
        if phase == .scan {
            let prefix = command.family == 0 ? try base(data, command: command, scanning: true)
                : try detailed(command, limit: data.count, scanning: true)
            segments[index] = Segment(present: true, prefix: prefix, digest: Data(SHA256.hash(data: data.prefix(prefix))))
            return
        }
        let saved = segments[index]
        guard saved.present, saved.prefix <= data.count,
              Data(SHA256.hash(data: data.prefix(saved.prefix))) == saved.digest else { throw AnnexDiagnosticsFailure.changedDuringRead }
        // Growing suffixes are deliberately excluded. A replaced committed prefix
        // fails, while normal busy-writer appends do not prevent extraction.
        if phase == .transform {
            if command.family == 0 { _ = try base(data.prefix(saved.prefix), command: command, scanning: false) }
            else { _ = try detailed(command, limit: saved.prefix, scanning: false) }
        }
    }
    mutating func handle(_ command: Command) throws {
        switch command.phase {
        case .scan, .transform, .validate:
            guard command.phase == phase else { throw AnnexDiagnosticsFailure.corrupt }
            try segment(command)
        case .finishScan:
            guard phase == .scan, step == 12, generation != nil, origin != .max else { throw AnnexDiagnosticsFailure.noRecords }
            transform = AnnexDiagnosticsExportTransform(origin: origin)
            writer = try AnnexDiagnosticsExportFileWriter(file: output,
                header: AnnexDiagnosticsExportHeader(origin: origin, end: end, missingSegments: missing))
            phase = .transform; step = 0
        case .finishTransform:
            guard phase == .transform, step == 12 else { throw AnnexDiagnosticsFailure.corrupt }
            try writer?.flush(); phase = .validate; step = 0
        case .finishValidate:
            guard phase == .validate, step == 12 else { throw AnnexDiagnosticsFailure.corrupt }
            // Ownership-transfer point, immediately before explicit publication.
            // Clear after this cannot recall the already authorized snapshot.
            phase = .commit
        case .commit:
            guard phase == .commit else { throw AnnexDiagnosticsFailure.corrupt }
            _ = try writer?.finish(); writer = nil
        }
    }
    mutating func cancel() { try? writer?.cancel(); writer = nil }
}

private func command() throws -> Command? {
    var bytes = Data()
    while let byte = try FileHandle.standardInput.read(upToCount: 1), !byte.isEmpty {
        if byte[0] == 10 {
            do { return try JSONDecoder().decode(Command.self, from: bytes) }
            catch { throw AnnexDiagnosticsFailure.corrupt }
        }
        guard bytes.count < 4_096 else { throw AnnexDiagnosticsFailure.oversized }
        bytes.append(byte)
    }
    guard bytes.isEmpty else { throw AnnexDiagnosticsFailure.corrupt }
    return nil
}
private func reply(_ value: Reply) {
    if var bytes = try? JSONEncoder().encode(value) { bytes.append(10); try? FileHandle.standardOutput.write(contentsOf: bytes) }
}

@main private struct DiagnosticsExportTool {
    static func main() {
        var session: Session?
        do {
            let args = CommandLine.arguments
            guard args.count == 6, args[1] == "--copy-protocol", args[2] == "--staging", args[4] == "--output" else { throw AnnexDiagnosticsFailure.unavailable }
            session = try Session(raw: URL(fileURLWithPath: args[3]), output: URL(fileURLWithPath: args[5]))
            while let next = try command() {
                try session?.handle(next)
                var response = Reply(status: .ok, failure: nil)
                if next.phase == .commit {
                    var usage = rusage()
                    if getrusage(RUSAGE_SELF, &usage) == 0 { response.peakResidentBytes = UInt64(max(0, usage.ru_maxrss)) }
                }
                reply(response)
            }
            session?.cancel()
        } catch {
            session?.cancel()
            reply(.init(status: .failed, failure: error as? AnnexDiagnosticsFailure ?? .unavailable))
            exit(1)
        }
    }
}
