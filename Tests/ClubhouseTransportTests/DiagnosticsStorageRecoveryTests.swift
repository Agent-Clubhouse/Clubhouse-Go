import Foundation
import Testing
@testable import ClubhouseTransport

@Suite("Diagnostics durable storage recovery", .serialized)
struct DiagnosticsStorageRecoveryTests {
    @Test(arguments: 0..<5)
    func reopeningAfterEveryClearPhaseRejectsOldSaltAndBothRings(_ phase: Int) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let baseDirectory = root.appendingPathComponent("base"), deepDirectory = root.appendingPathComponent("deep")
        let original = AnnexPerformanceLog(directory: baseDirectory)
        let old = try await original.identityMaterial()
        var baseRecord = AnnexPerformanceRecord(chat: .init(salt: old.salt, host: "fixture-host", agent: "fixture-agent"))
        baseRecord.redraws[0] = 9
        try await original.append([baseRecord], epoch: old.epoch)
        let originalDeep = AnnexDetailedPerformanceLog(directory: deepDirectory)
        let deepRecord = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: old.captureGeneration,
            payload: .interval(baseRecord), chat: baseRecord.chat)
        try await originalDeep.append([deepRecord], epoch: 0)
        // The exact production durable commit, then selected cleanup prefixes.
        // Fresh actor instances model loss of every in-memory cache after death.
        let newGeneration = AnnexDiagnosticsCaptureGeneration.random()
        try AnnexDiagnosticsBaseStorage.commitHeader(newGeneration, directory: baseDirectory, phase: .clearing)
        if phase >= 1 { try FileManager.default.removeItem(at: baseDirectory.appendingPathComponent("salt")) }
        if phase >= 2 {
            for index in 1..<AnnexPerformanceLog.segments {
                let file = baseDirectory.appendingPathComponent(AnnexDiagnosticsBaseStorage.filename(index))
                if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
            }
        }
        if phase >= 3 { try await originalDeep.clear() }
        // phase4 is immediately before ready; old private material is still not
        // current until the final durable ready commit has actually completed.
        let reopened = AnnexPerformanceLog(directory: baseDirectory)
        let reopenedDeep = AnnexDetailedPerformanceLog(directory: deepDirectory)
        #expect(try await reopened.needsClearRecovery())
        await #expect(throws: AnnexDiagnosticsFailure.cancelled) { try await reopened.identityMaterial() }
        await #expect(throws: AnnexDiagnosticsFailure.cancelled) { try await reopened.localSnapshot() }
        #expect(throws: AnnexDiagnosticsFailure.cancelled) { try AnnexDiagnosticsBaseStorage.snapshot(directory: baseDirectory) }
        if phase == 0 { #expect(try Data(contentsOf: baseDirectory.appendingPathComponent("salt")) == old.salt) }
        try await reopened.clear(recovering: true, deferFinish: true)
        try await reopenedDeep.clear()
        try await reopened.finishClear()
        let material = try await reopened.identityMaterial()
        #expect(material.captureGeneration == newGeneration)
        #expect(material.salt != old.salt)
        #expect(try await reopened.localSnapshot().records.isEmpty)
        let snapshot = try await reopened.localSnapshot()
        let isolatedScope = AnnexDiagnosticsCaptureFence()
        await #expect(throws: AnnexDiagnosticsFailure.noRecords) {
            try await reopenedDeep.export(base: snapshot, fence: isolatedScope.captureToken())
        }
    }
    @Test func generationLessLegacyDataIsDiscardedRatherThanRelabeled() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let oldSalt = Data(repeating: 71, count: 32)
        try oldSalt.write(to: root.appendingPathComponent("salt"))
        var legacy = try JSONEncoder().encode(AnnexPerformanceRecord()); legacy.append(10)
        try legacy.write(to: root.appendingPathComponent(AnnexDiagnosticsBaseStorage.filename(0)))
        let log = AnnexPerformanceLog(directory: root)
        #expect(try await log.needsClearRecovery())
        await #expect(throws: AnnexDiagnosticsFailure.cancelled) { try await log.salt() }
        try await log.clear(recovering: true)
        #expect(try await log.localSnapshot().records.isEmpty)
        #expect(try await log.salt() != oldSalt)
    }
    @Test func missingAuthorityDoesNotAdoptOrphanedDetailedSegments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = AnnexPerformanceLog(directory: root.appendingPathComponent("base"))
        let deep = AnnexDetailedPerformanceLog(directory: root.appendingPathComponent("deep"))
        let previous = AnnexDiagnosticsCaptureGeneration.random()
        try await deep.append([.init(session: .random(), captureGeneration: previous, payload: .frames(.init()))], epoch: 0)
        #expect(try await !base.hasReadyAuthority())
        #expect(try await deep.hasStoredSegments())
        try await base.clear(recovering: true, deferFinish: true)
        try await deep.clear(); try await base.finishClear()
        #expect(try await !deep.hasStoredSegments())
        #expect(try await base.identityMaterial().captureGeneration != previous)
    }
    @Test func smallFramesRotateBeforeTheReaderChunkLimitAndRestartRemainsReadable() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let base = AnnexPerformanceLog(directory: root.appendingPathComponent("base"))
        let material = try await base.identityMaterial()
        let directory = root.appendingPathComponent("deep"), writer = AnnexDetailedPerformanceLog(directory: root.appendingPathComponent("deep"))
        let record = AnnexDetailedPerformanceRecord(session: .random(), captureGeneration: material.captureGeneration, payload: .frames(.init()))
        for _ in 0..<AnnexDiagnosticsChunkCodec.maximumSegmentChunks { try await writer.append([record], epoch: 0) }
        let first = directory.appendingPathComponent("timeline-0.bin")
        let before = try first.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        #expect(before < AnnexDetailedPerformanceLog.segmentBytes, "This regression reaches the chunk-count bound before the byte bound")
        let reopened = AnnexDetailedPerformanceLog(directory: directory)
        try await reopened.append([record], epoch: 0)
        #expect(try first.resourceValues(forKeys: [.fileSizeKey]).fileSize == before)
        #expect(FileManager.default.fileExists(atPath: directory.appendingPathComponent("timeline-1.bin").path))
        let scope = AnnexDiagnosticsCaptureFence(), snapshot = try await base.localSnapshot()
        let export = try await reopened.export(base: snapshot, fence: scope.captureToken())
        #expect(export.records == UInt64(AnnexDiagnosticsChunkCodec.maximumSegmentChunks + 1))
        try await reopened.release(export.lease)
    }
    @Test func restartKeepsCommittedRecordsAndRepairsTruncatedBatchBeforeAppend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let generation = AnnexDiagnosticsCaptureGeneration.random(), session = AnnexPerformanceRecord.ChatID.random()
        let writer = AnnexDetailedPerformanceLog(directory: root)
        let record = AnnexDetailedPerformanceRecord(session: session, captureGeneration: generation, payload: .frames(.init()))
        try await writer.append([record], epoch: 0)
        let file = root.appendingPathComponent("timeline-0.bin")
        let committed = try Data(contentsOf: file)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd(); try handle.write(contentsOf: committed.prefix(committed.count / 2)); try handle.close()
        let reopened = AnnexDetailedPerformanceLog(directory: root)
        try await reopened.append([record], epoch: 0)
        let result = try Data(contentsOf: file), reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        var offset: UInt64 = 0, ordinals: [UInt64] = []
        while let header = try AnnexDiagnosticsChunkCodec.header(handle: reader, offset: offset, limit: UInt64(result.count), kind: .stored) {
            let plain = try AnnexDiagnosticsChunkCodec.decode(header, handle: reader)
            ordinals += try AnnexDiagnosticsRecordCodec.records(plain, header: header).map(\.sequence)
            offset = header.endOffset
        }
        #expect(ordinals == [1, 2] && offset == result.count)
        let epoch = await reopened.currentEpoch()
        try await reopened.clear()
        try await reopened.append([record], epoch: epoch)
        #expect(!FileManager.default.fileExists(atPath: file.path), "A delayed pre-Clear batch cannot recreate a segment")
    }
    @Test func rotationOfAuthoritativeBaseSlotCannotRestoreAnOldGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let log = AnnexPerformanceLog(directory: root)
        let material = try await log.identityMaterial()
        var record = AnnexPerformanceRecord()
        record.stalls = (0..<20).map { _ in .init(milliseconds: 150, screen: .chat) }
        for _ in 0..<500 { try await log.append([record], epoch: material.epoch) }
        let first = try AnnexDiagnosticsBaseStorage.snapshot(directory: root)
        #expect(first.generation == material.captureGeneration && !first.records.isEmpty)
        try await log.clear(deferFinish: true)
        try await log.append([record], epoch: material.epoch)
        #expect(throws: AnnexDiagnosticsFailure.cancelled) { try AnnexDiagnosticsBaseStorage.snapshot(directory: root) }
        try await log.finishClear()
        let next = try await log.identityMaterial()
        #expect(next.captureGeneration != material.captureGeneration)
        try await log.append([record], epoch: material.epoch)
        #expect(try await log.localSnapshot().records.isEmpty)
        for _ in 0..<500 { try await log.append([record], epoch: next.epoch) }
        let reopened = AnnexPerformanceLog(directory: root)
        #expect(try await reopened.localSnapshot().generation == next.captureGeneration)
        #expect(try await reopened.localSnapshot().records.count > 0)
    }
}
