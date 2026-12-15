import Foundation
import Testing
import Darwin
@testable import ClubhouseTransport

@Suite("Typed Mac diagnostics copy protocol", .serialized)
struct DiagnosticsCopyProtocolTests {
    private struct Fixture {
        let root: URL, baseDirectory: URL, deepDirectory: URL
        let base: AnnexPerformanceLog, deep: AnnexDetailedPerformanceLog
        let generation: AnnexDiagnosticsCaptureGeneration
        let session: AnnexPerformanceRecord.ChatID
        let chat: AnnexPerformanceRecord.ChatID
        static func make() async throws -> Self {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: root.appendingPathComponent("raw"), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let baseDirectory = root.appendingPathComponent("source/base"), deepDirectory = root.appendingPathComponent("source/deep")
            let base = AnnexPerformanceLog(directory: baseDirectory), deep = AnnexDetailedPerformanceLog(directory: deepDirectory)
            let material = try await base.identityMaterial()
            let chat = AnnexPerformanceRecord.ChatID(salt: material.salt, host: "PRIVATE_HOST_FIXTURE", project: "PRIVATE_PROJECT_FIXTURE", agent: "PRIVATE_AGENT_FIXTURE")
            var baseRecord = AnnexPerformanceRecord(chat: chat); baseRecord.redraws[0] = 9
            try await base.append([baseRecord], epoch: material.epoch)
            let session = AnnexPerformanceRecord.ChatID.random()
            try await deep.append([.init(session: session, captureGeneration: material.captureGeneration, payload: .interval(baseRecord), chat: chat)], epoch: 0)
            return .init(root: root, baseDirectory: baseDirectory, deepDirectory: deepDirectory, base: base, deep: deep,
                generation: material.captureGeneration, session: session, chat: chat)
        }
        func step(_ client: DiagnosticsHelperClient, phase: String, slot: Int) throws {
            let family = slot < 4 ? 0 : 1, index = slot < 4 ? slot : slot - 4
            let name = family == 0 ? AnnexDiagnosticsBaseStorage.filename(index) : "timeline-\(index).bin"
            let source = (family == 0 ? baseDirectory : deepDirectory).appendingPathComponent(name)
            let destination = root.appendingPathComponent("raw").appendingPathComponent(name)
            let exists = FileManager.default.fileExists(atPath: source.path)
            defer { try? FileManager.default.removeItem(at: destination) }
            if exists {
                try FileManager.default.copyItem(at: source, to: destination)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            }
            try client.call(phase, family: family, index: index, present: exists)
        }
        func pass(_ client: DiagnosticsHelperClient, _ phase: String) throws {
            let order = phase == "validate" ? Array(1..<12) + [0] : Array(0..<12)
            for slot in order { try step(client, phase: phase, slot: slot) }
            try client.call("finish_" + phase)
        }
        func exported() throws -> [AnnexDiagnosticsExportLine] {
            let file = root.appendingPathComponent("review.diagnostics"), bytes = try Data(contentsOf: file)
            let handle = try FileHandle(forReadingFrom: file); defer { try? handle.close() }
            var offset: UInt64 = 0, lines: [AnnexDiagnosticsExportLine] = []
            while let header = try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: offset, limit: UInt64(bytes.count), kind: .exported) {
                #expect(header.generation == nil)
                let data = try AnnexDiagnosticsChunkCodec.decode(header, handle: handle)
                for forbidden in ["PRIVATE_HOST_FIXTURE", "PRIVATE_PROJECT_FIXTURE", "PRIVATE_AGENT_FIXTURE", "captureGeneration", "unixMilliseconds", "uptimeMicroseconds", "receipt"] {
                    #expect(!String(decoding: data, as: UTF8.self).contains(forbidden))
                }
                try AnnexDiagnosticsRecordCodec.lines(data) { lines.append(try JSONDecoder().decode(AnnexDiagnosticsExportLine.self, from: $0)) }
                offset = header.endOffset
            }
            return lines
        }
    }
    private func exportedHeader(_ file: URL) throws -> AnnexDiagnosticsExportHeader {
        let size = try #require(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let reader = try FileHandle(forReadingFrom: file); defer { try? reader.close() }
        let header = try #require(try AnnexDiagnosticsChunkCodec.header(handle: reader, offset: 0, limit: UInt64(size), kind: .exported))
        let line = try JSONDecoder().decode(AnnexDiagnosticsExportLine.self, from: AnnexDiagnosticsChunkCodec.decode(header, handle: reader))
        guard case .header(let value) = line else { throw AnnexDiagnosticsFailure.corrupt }
        return value
    }
    @Test func appAndHelperPublishTheSameHonestMissingSegmentMask() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let snapshot = try await fixture.base.localSnapshot(), scope = AnnexDiagnosticsCaptureFence()
        #expect(snapshot.missingSegments == 0b1110)
        let app = try await fixture.deep.export(base: snapshot, fence: scope.captureToken())
        #expect(try exportedHeader(app.file).missingSegments == 0xFEE)
        try await fixture.deep.release(app.lease)
        let helper = try DiagnosticsHelperClient(root: fixture.root); defer { helper.stop() }
        for phase in ["scan", "transform", "validate"] { try fixture.pass(helper, phase) }
        try helper.call("commit")
        #expect(try exportedHeader(fixture.root.appendingPathComponent("review.diagnostics")).missingSegments == 0xFEE)
    }
    @Test func malformedSecondaryBaseHeadersFailBothExportPathsBeforePublication() async throws {
        for variant in 0..<4 {
            let fixture = try await Fixture.make()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let valid = try AnnexDiagnosticsBaseStorage.encodedHeader(fixture.generation)
            let bytes: Data, expected: AnnexDiagnosticsFailure
            switch variant {
            case 0: bytes = Data("not-json\n".utf8); expected = .corrupt
            case 1: bytes = Data(repeating: 32, count: AnnexPerformanceLog.segmentBytes + 1); expected = .oversized
            case 2:
                bytes = Data(String(decoding: valid, as: UTF8.self).replacingOccurrences(of: "\"schema\":2", with: "\"schema\":99").utf8)
                #expect(bytes != valid); expected = .unsupportedSchema
            default: var line = Data(repeating: 32, count: 33 * 1_024); line.append(10); bytes = line; expected = .oversized
            }
            try bytes.write(to: fixture.baseDirectory.appendingPathComponent(AnnexDiagnosticsBaseStorage.filename(1)))
            await #expect(throws: expected) { try await fixture.base.localSnapshot() }
            #expect(!FileManager.default.fileExists(atPath: fixture.deepDirectory.appendingPathComponent("export.diagnostics").path))
            let client = try DiagnosticsHelperClient(root: fixture.root); defer { client.stop() }
            try fixture.step(client, phase: "scan", slot: 0)
            #expect(throws: expected) { try fixture.step(client, phase: "scan", slot: 1) }
            client.process.waitUntilExit()
            #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("review.diagnostics").path))
        }
    }
    private func invalidCounters(_ variant: Int) -> AnnexPerformanceRecord {
        var record = AnnexPerformanceRecord(), workspace = AnnexPerformanceRecord.Workspace()
        switch variant {
        case 0: workspace.snapshotCount = -1
        case 1: workspace.snapshotBytes = -1
        case 2: workspace.restRefreshCount = -1
        case 3..<6: record.work[variant - 3].count = -1
        case 6..<9: record.work[variant - 6].maxMicroseconds = 1
        default:
            var timing = AnnexPerformanceRecord.Timing()
            if variant < 12 { timing.count = -1 } else { timing.maxMicroseconds = 1 }
            switch (variant - 9) % 3 { case 0: workspace.decode = timing; case 1: workspace.apply = timing; default: workspace.catalog = timing }
        }
        record.workspace = workspace; return record
    }
    @Test func malformedBaseAndNestedIntervalsRejectEveryCounterAndTimingDomain() async throws {
        for variant in 0..<15 {
            for nested in [false, true] {
                let fixture = try await Fixture.make()
                defer { try? FileManager.default.removeItem(at: fixture.root) }
                let invalid = invalidCounters(variant)
                #expect(throws: AnnexDiagnosticsFailure.corrupt) { try AnnexDiagnosticsExportTransform.validate(invalid) }
                if nested {
                    var stored = AnnexDetailedPerformanceRecord(session: fixture.session, captureGeneration: fixture.generation, payload: .interval(invalid))
                    stored.sequence = 1
                    var plain = try JSONEncoder().encode(stored); plain.append(10)
                    var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0); bounds.include(stored)
                    let frame = try AnnexDiagnosticsChunkCodec.encodeStored(plain, first: 1, last: 1, bounds: bounds, generation: fixture.generation)
                    try frame.write(to: fixture.deepDirectory.appendingPathComponent("timeline-0.bin"), options: .atomic)
                } else {
                    // Both production writers reject invalid metrics. Seed a
                    // malformed on-disk fixture without bypassing export checks.
                    var bytes = try AnnexDiagnosticsBaseStorage.encodedHeader(fixture.generation)
                    bytes.append(try JSONEncoder().encode(AnnexDiagnosticsBaseStorage.Line.record(invalid))); bytes.append(10)
                    try bytes.write(to: fixture.baseDirectory.appendingPathComponent(AnnexDiagnosticsBaseStorage.filename(0)), options: .atomic)
                }
                let scope = AnnexDiagnosticsCaptureFence()
                await #expect(throws: AnnexDiagnosticsFailure.corrupt) {
                    let snapshot = try await fixture.base.localSnapshot()
                    return try await fixture.deep.export(base: snapshot, fence: scope.captureToken())
                }
                #expect(!FileManager.default.fileExists(atPath: fixture.deepDirectory.appendingPathComponent("export.diagnostics").path))
                let client = try DiagnosticsHelperClient(root: fixture.root); defer { client.stop() }
                if nested {
                    try fixture.pass(client, "scan")
                    for slot in 0..<4 { try fixture.step(client, phase: "transform", slot: slot) }
                    #expect(throws: AnnexDiagnosticsFailure.corrupt) { try fixture.step(client, phase: "transform", slot: 4) }
                } else { #expect(throws: AnnexDiagnosticsFailure.corrupt) { try fixture.step(client, phase: "scan", slot: 0) } }
                client.process.waitUntilExit()
                #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("review.diagnostics").path))
            }
        }
    }
    @Test func busyWriterSuffixesAreExcludedAndEachPullUsesFreshAliases() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let first = try DiagnosticsHelperClient(root: fixture.root); defer { first.stop() }
        try fixture.pass(first, "scan")
        // New activity after scan is a growing suffix, not a changed committed
        // snapshot. It must not make a busy phone impossible to extract from.
        let added = AnnexDetailedPerformanceRecord(session: fixture.session, captureGeneration: fixture.generation,
            payload: .refresh(.init(.safety, .started)), chat: fixture.chat)
        try await fixture.deep.append([added], epoch: 0)
        try fixture.pass(first, "transform"); try fixture.pass(first, "validate"); try first.call("commit")
        let original = try fixture.exported()
        let firstRecords = original.compactMap { if case .record(let value) = $0 { value } else { nil } }
        #expect(firstRecords.count == 2)
        #expect(firstRecords[0].chat == firstRecords[1].chat)
        #expect(try JSONEncoder().encode(firstRecords[0].chat) != JSONEncoder().encode(fixture.chat))
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("review.diagnostics"))
        let second = try DiagnosticsHelperClient(root: fixture.root); defer { second.stop() }
        try fixture.pass(second, "scan"); try fixture.pass(second, "transform"); try fixture.pass(second, "validate"); try second.call("commit")
        let secondRecords = try fixture.exported().compactMap { if case .record(let value) = $0 { value } else { nil } }
        #expect(secondRecords.count == 3)
        #expect(secondRecords[0].chat != firstRecords[0].chat)
    }
    @Test func clearDuringTransformOrImmediatelyBeforeValidationRevokesPendingOutput() async throws {
        for afterTransform in [false, true] {
            let fixture = try await Fixture.make()
            defer { try? FileManager.default.removeItem(at: fixture.root) }
            let client = try DiagnosticsHelperClient(root: fixture.root); defer { client.stop() }
            try fixture.pass(client, "scan")
            if afterTransform { try fixture.pass(client, "transform") }
            try await fixture.base.clear(deferFinish: true)
            if afterTransform {
                for slot in 1..<12 { try fixture.step(client, phase: "validate", slot: slot) }
                #expect(throws: AnnexDiagnosticsFailure.changedDuringRead) { try fixture.step(client, phase: "validate", slot: 0) }
            } else {
                #expect(throws: AnnexDiagnosticsFailure.changedDuringRead) { try fixture.step(client, phase: "transform", slot: 0) }
            }
            client.process.waitUntilExit()
            #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("review.diagnostics").path))
        }
    }
    @Test func clearAndProcessRestartDuringPullCannotMixIdentityEpochs() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let client = try DiagnosticsHelperClient(root: fixture.root); defer { client.stop() }
        try fixture.pass(client, "scan")
        let executable = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/debug/diagnostics-storage-probe")
        func probe(_ arguments: [String], expected: String, killAtCheckpoint: Bool) throws {
            let process = Process(), output = Pipe()
            process.executableURL = executable; process.arguments = arguments
            process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
            try process.run()
            defer {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit(); try? output.fileHandleForReading.close()
            }
            let line = try diagnosticsFixtureLine(output)
            try #require(line == expected)
            if killAtCheckpoint { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            if !killAtCheckpoint { #expect(process.terminationStatus == 0) }
        }
        let source = fixture.root.appendingPathComponent("source").path
        // Kill only the owned fixture process immediately after durable authority
        // changes, with its old salt deliberately still on disk.
        try probe(["interrupt", source, "0"], expected: "READY\n", killAtCheckpoint: true)
        try probe(["recover", source], expected: "RECOVERED\n", killAtCheckpoint: false)
        #expect(throws: AnnexDiagnosticsFailure.changedDuringRead) { try fixture.step(client, phase: "transform", slot: 0) }
        client.process.waitUntilExit()
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("review.diagnostics").path))
    }
    @Test func malformedCompressedPayloadCannotPublishAliasesOrLeaveAPreparedArtifact() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.deepDirectory.appendingPathComponent("timeline-0.bin")
        var data = try Data(contentsOf: file)
        try #require(data[4] == 1)
        data.append(contentsOf: [0, 255, 0])
        let encoded = data.count - 61
        for index in 0..<4 { data[5 + index] = UInt8(truncatingIfNeeded: encoded >> (index * 8)) }
        try data.write(to: file, options: .atomic)
        let client = try DiagnosticsHelperClient(root: fixture.root); defer { client.stop() }
        try fixture.pass(client, "scan")
        for slot in 0..<4 { try fixture.step(client, phase: "transform", slot: slot) }
        #expect(throws: AnnexDiagnosticsFailure.corrupt) { try fixture.step(client, phase: "transform", slot: 4) }
        client.process.waitUntilExit()
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("review.diagnostics").path))
        let scope = AnnexDiagnosticsCaptureFence(), snapshot = try await fixture.base.localSnapshot()
        await #expect(throws: AnnexDiagnosticsFailure.corrupt) { try await fixture.deep.export(base: snapshot, fence: scope.captureToken()) }
        #expect(!FileManager.default.fileExists(atPath: fixture.deepDirectory.appendingPathComponent("export.diagnostics").path))
    }
    @Test func replacedCommittedPrefixIsNotMistakenForAnAppend() async throws {
        let fixture = try await Fixture.make()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let client = try DiagnosticsHelperClient(root: fixture.root); defer { client.stop() }
        try fixture.pass(client, "scan")
        var replacement = AnnexDetailedPerformanceRecord(session: fixture.session, captureGeneration: fixture.generation, payload: .network(.init(endpoint: .socket, phase: .started)))
        replacement.sequence = 2
        var plain = try JSONEncoder().encode(replacement); plain.append(10)
        var bounds = AnnexDiagnosticsChunkCodec.Bounds(first: .max, last: 0); bounds.include(replacement)
        let frame = try AnnexDiagnosticsChunkCodec.encodeStored(plain, first: 2, last: 2, bounds: bounds, generation: fixture.generation)
        try frame.write(to: fixture.deepDirectory.appendingPathComponent("timeline-0.bin"), options: .atomic)
        for slot in 0..<4 { try fixture.step(client, phase: "transform", slot: slot) }
        #expect(throws: AnnexDiagnosticsFailure.changedDuringRead) { try fixture.step(client, phase: "transform", slot: 4) }
        client.process.waitUntilExit()
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("review.diagnostics").path))
    }
}
