import Foundation
import Testing
@testable import ClubhouseTransport

struct PerformanceLogTests {
    private func exportedRecords(_ data: Data) throws -> [AnnexDiagnosticsExportRecord] {
        try data.split(separator: 10).compactMap {
            switch try JSONDecoder().decode(AnnexDiagnosticsExportLine.self, from: Data($0)) {
            case .header: nil
            case .record(let value): value
            }
        }
    }

    @Test func identityIsSaltedAndWireFieldsCannotCarryFixtureText() throws {
        let fixtures = ["PRIVATE_CHAT_9fda", "SECRET_TOOL_49a8", "FILE_99af.swift", "/private/fixture/path", "https://fixture.invalid/private", "AGENT_ff49", "PROJECT_aa18", "HOST_883a", "USER_ab12", "TOKEN_82bb"]
        let salt = Data(repeating: 0xab, count: 32)
        let id = AnnexPerformanceRecord.ChatID(salt: salt, host: fixtures[7], agent: fixtures[5])
        #expect(id == .init(salt: salt, host: fixtures[7], agent: fixtures[5]))
        #expect(id != .init(salt: Data(repeating: 0xcd, count: 32), host: fixtures[7], agent: fixtures[5]))
        var record = AnnexPerformanceRecord(chat: id)
        for fixture in fixtures { record.events[AnnexPerformanceRecord.Event(wireKind: fixture).rawValue] += 1 }
        record.state.transcriptBytes = fixtures[0].utf8.count
        record.state.toolOutputBytes = fixtures[1].utf8.count
        let encoded = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        for fixture in fixtures { #expect(!encoded.contains(fixture)) }
        #expect(!encoded.contains(String(decoding: salt, as: UTF8.self)))
    }

    @Test func workspaceIngressHasNumericTimingsAndStopsInBackground() throws {
        let ingress = AnnexPerformanceIngress()
        ingress.setActive(true)
        ingress.snapshotDecoded(bytes: 1_700_000, nanoseconds: 25_000_000)
        ingress.snapshotApplied(nanoseconds: 150_000_000)
        ingress.catalogRebuilt(nanoseconds: 90_000_000)
        ingress.restRefresh()
        let value = ingress.drain()
        #expect(value.snapshotCount == 1 && value.snapshotBytes == 1_700_000)
        #expect(value.decode.totalMicroseconds == 25_000 && value.apply.maxMicroseconds == 150_000)
        #expect(value.catalog.count == 1 && value.restRefreshCount == 1)
        ingress.setActive(false)
        ingress.snapshotDecoded(bytes: 1_700_000, nanoseconds: 1)
        ingress.snapshotApplied(nanoseconds: 1); ingress.catalogRebuilt(nanoseconds: 1); ingress.restRefresh()
        #expect(ingress.drain().isEmpty)
    }

    @Test func exportsRemapKeysWithinEachExportAndClearRotatesSalt() async throws {
        let fence = AnnexDiagnosticsCaptureFence()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = AnnexPerformanceLog(directory: directory)
        let salt = try await log.salt()
        let stored = AnnexPerformanceRecord.ChatID(salt: salt, host: "host", agent: "agent")
        let record = AnnexPerformanceRecord(chat: stored)
        try await log.append([record, record])
        let first = try exportedRecords(await log.export(fence: fence.captureToken())), second = try exportedRecords(await log.export(fence: fence.captureToken()))
        #expect(first[0].chat == first[1].chat)
        #expect(first[0].chat != second[0].chat)
        #expect(try JSONEncoder().encode(first[0].chat) != JSONEncoder().encode(stored))
        let oldEpoch = await log.currentEpoch()
        try await log.clear()
        try await log.append([record], epoch: oldEpoch)
        #expect(try await log.export(fence: fence.captureToken()).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("salt").path))
        #expect(try await log.salt() != salt)
    }

    @Test func fixtureExportsUseTheirOwnRevocableFence() async throws {
        let fence = AnnexDiagnosticsCaptureFence()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = AnnexPerformanceLog(directory: directory)
        try await log.append([AnnexPerformanceRecord()])
        let token = fence.captureToken()
        #expect(try !exportedRecords(await log.export(fence: token)).isEmpty)
        fence.advance()
        await #expect(throws: AnnexDiagnosticsFailure.cancelled) { try await log.export(fence: token) }
    }

    @Test func interruptedTailIsNeverExportedOrJoinedToTheNextRecord() async throws {
        let fence = AnnexDiagnosticsCaptureFence()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = AnnexPerformanceLog(directory: directory)
        let first = AnnexPerformanceRecord(at: Date(timeIntervalSince1970: 1))
        let second = AnnexPerformanceRecord(at: Date(timeIntervalSince1970: 2))
        try await log.append([first])
        let file = directory.appendingPathComponent("performance-0.jsonl")
        func interrupt(_ bytes: Data) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: bytes)
        }
        try interrupt(Data("{\"schema\":1".utf8))
        #expect(try exportedRecords(await log.export(fence: fence.captureToken())).count == 1)
        try await log.append([second])
        #expect(try exportedRecords(await log.export(fence: fence.captureToken())).map(\.millisecondsSinceStart) == [0, 1_000])
        // Even valid JSON without its final newline is an uncommitted tail.
        try interrupt(JSONEncoder().encode(first))
        #expect(try exportedRecords(await log.export(fence: fence.captureToken())).count == 2)
        try await log.append([second])
        #expect(try exportedRecords(await log.export(fence: fence.captureToken())).count == 3)
        #expect(try await log.localSnapshot().records.count == 3)
        let committed = try Data(contentsOf: file)
        #expect(committed.last == 10)
        #expect(committed.split(separator: 10).count == 4, "One authority header plus three complete records")
    }

    @Test func rotationIsBoundedPersistentAndClearExcludesSaltFromExport() async throws {
        let fence = AnnexDiagnosticsCaptureFence()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let log = AnnexPerformanceLog(directory: directory)
        let salt = try await log.salt()
        #expect(salt.count == 32)
        let reopened = AnnexPerformanceLog(directory: directory)
        #expect(try await reopened.salt() == salt)
        #expect(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        var record = AnnexPerformanceRecord()
        record.stalls = (0..<20).map { _ in .init(milliseconds: 150, screen: .chat) }
        for i in 0..<450 { record.unixMilliseconds = Int64(i); try await log.append([record]) }
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
        let total = try files.reduce(0) { try $0 + $1.resourceValues(forKeys: [.fileSizeKey]).fileSize! }
        #expect(files.count <= AnnexPerformanceLog.segments + 1)
        #expect(total <= AnnexPerformanceLog.segmentBytes * AnnexPerformanceLog.segments + 32)
        let exported = try await log.export(fence: fence.captureToken())
        let records = try exportedRecords(exported)
        #expect(records.count < 450)
        let snapshot = try await log.localSnapshot()
        #expect(snapshot.records.contains { $0.unixMilliseconds == 449 })
        #expect(records.count == snapshot.records.count)
        #expect(exported.range(of: salt) == nil)
        try await log.clear()
        #expect(try await log.export(fence: fence.captureToken()).isEmpty)
        #expect(try await log.salt() != salt)
    }
}
