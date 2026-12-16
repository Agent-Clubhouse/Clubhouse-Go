import Foundation
import Testing
@testable import ClubhouseTransport

@Suite("Detailed diagnostics full ring bounds", .serialized)
struct DiagnosticsRingBoundsTests {
    private struct Random {
        var state: UInt64 = 0xd742a56b93c08e11
        mutating func next() -> UInt64 {
            state ^= state << 13; state ^= state >> 7; state ^= state << 17
            return state
        }
        mutating func integer() -> Int { Int(next() & UInt64(Int.max)) }
    }
    private func metadata(_ directory: URL) throws -> (bytes: Int, first: UInt64, last: UInt64, files: Int) {
        var bytes = 0, first = UInt64.max, last: UInt64 = 0, files = 0
        for index in 0..<AnnexDetailedPerformanceLog.segments {
            let file = directory.appendingPathComponent("timeline-\(index).bin")
            guard FileManager.default.fileExists(atPath: file.path) else { continue }
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize!
            #expect(size <= AnnexDetailedPerformanceLog.segmentBytes)
            bytes += size; files += 1
            let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
            var offset: UInt64 = 0
            while let header = try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: offset, limit: UInt64(size), kind: .stored) {
                first = min(first, header.firstOrdinal); last = max(last, header.lastOrdinal); offset = header.endOffset
            }
            #expect(offset == size)
        }
        return (bytes, first, last, files)
    }
    @Test func fullSizeRotationRestartAndExportLeaseStayBounded() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(at: root.appendingPathComponent("raw"), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let base = AnnexPerformanceLog(directory: root.appendingPathComponent("base"))
        let material = try await base.identityMaterial(), session = AnnexPerformanceRecord.ChatID.random()
        let directory = root.appendingPathComponent("deep")
        let writer = AnnexDetailedPerformanceLog(directory: directory)
        var random = Random(), sent: UInt64 = 0, didRotate = false
        // High-entropy numeric metrics exercise the actual 16MiB disk ring;
        // repeated-zero fixtures would only prove a compressed toy capacity.
        for batch in 0..<400 {
            var values: [AnnexDetailedPerformanceRecord] = []
            for _ in 0..<64 {
                var interval = AnnexPerformanceRecord()
                interval.redraws = interval.redraws.map { _ in random.integer() }
                interval.events = interval.events.map { _ in random.integer() }
                for index in interval.work.indices {
                    interval.work[index].count = random.integer()
                    interval.work[index].totalMicroseconds = random.next()
                    let total = interval.work[index].totalMicroseconds
                    interval.work[index].maxMicroseconds = total > 0 ? random.next() % total : 0
                }
                interval.stalls = (0..<20).map { _ in
                    var stall = AnnexPerformanceRecord.Stall(milliseconds: max(100, random.integer()), screen: .chat)
                    stall.unixMilliseconds = Int64(random.next() % 253_402_300_799_999)
                    return stall
                }
                values.append(.init(session: session, captureGeneration: material.captureGeneration,
                    relativeMicroseconds: sent, payload: .interval(interval)))
                sent += 1
            }
            try await writer.append(values, epoch: 0)
            if batch.isMultiple(of: 10) {
                let state = try metadata(directory)
                #expect(state.bytes <= 16 * 1_024 * 1_024)
                if state.files == 8 && state.first > 1 { didRotate = true; break }
            }
        }
        #expect(didRotate, "The fixture must actually replace an oldest ring segment")
        let beforeRestart = try metadata(directory)
        #expect(beforeRestart.last == sent)
        let reopened = AnnexDetailedPerformanceLog(directory: directory)
        try await reopened.append([.init(session: session, captureGeneration: material.captureGeneration,
            payload: .refresh(.init(.safety, .started)))], epoch: 0)
        let afterRestart = try metadata(directory)
        #expect(afterRestart.last == sent + 1 && afterRestart.bytes <= 16 * 1_024 * 1_024)
        let snapshot = try await base.localSnapshot(), scope = AnnexDiagnosticsCaptureFence()
        let export = try await reopened.export(base: snapshot, fence: scope.captureToken())
        let size = try export.file.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        #expect(size > 0 && size <= 32 * 1_024 * 1_024)
        await #expect(throws: AnnexDiagnosticsFailure.exportBusy) {
            try await reopened.export(base: snapshot, fence: scope.captureToken())
        }
        try await reopened.release(UUID())
        #expect(FileManager.default.fileExists(atPath: export.file.path), "An old review callback cannot release a newer lease")
        try await reopened.release(export.lease)
        #expect(!FileManager.default.fileExists(atPath: export.file.path))
        let second = try await reopened.export(base: snapshot, fence: scope.captureToken())
        let freshProcess = AnnexDetailedPerformanceLog(directory: directory)
        try await freshProcess.cleanupOrphanedExports()
        #expect(!FileManager.default.fileExists(atPath: second.file.path))
        let helper = try DiagnosticsHelperClient(root: root); defer { helper.stop() }
        var peakRawBytes = 0
        for phase in ["scan", "transform", "validate"] {
            let order = phase == "validate" ? Array(1..<12) + [0] : Array(0..<12)
            for slot in order {
                let family = slot < 4 ? 0 : 1, index = slot < 4 ? slot : slot - 4
                let name = family == 0 ? AnnexDiagnosticsBaseStorage.filename(index) : "timeline-\(index).bin"
                let source = (family == 0 ? root.appendingPathComponent("base") : directory).appendingPathComponent(name)
                let destination = root.appendingPathComponent("raw").appendingPathComponent(name)
                let present = FileManager.default.fileExists(atPath: source.path)
                if present {
                    try FileManager.default.copyItem(at: source, to: destination)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                    let bytes = try destination.resourceValues(forKeys: [.fileSizeKey]).fileSize!
                    peakRawBytes = max(peakRawBytes, bytes)
                    #expect(bytes <= 2 * 1_024 * 1_024)
                }
                try helper.call(phase, family: family, index: index, present: present)
                if present { try FileManager.default.removeItem(at: destination) }
            }
            try helper.call("finish_" + phase)
        }
        let peakMemory = try #require(try helper.call("commit"))
        #expect(peakMemory > 0 && peakMemory < 128 * 1_024 * 1_024, "The isolated typed helper must not inflate the whole ring")
        let pulledBytes = try root.appendingPathComponent("review.diagnostics").resourceValues(forKeys: [.fileSizeKey]).fileSize!
        #expect(pulledBytes > 0 && pulledBytes <= 32 * 1_024 * 1_024)
        print("DIAGNOSTICS_FULL_RING records=\(sent + 1) ringBytes=\(afterRestart.bytes) exportBytes=\(size) helperExportBytes=\(pulledBytes) rawStagingPeakBytes=\(peakRawBytes) helperPeakResidentBytes=\(peakMemory)")
    }
}
