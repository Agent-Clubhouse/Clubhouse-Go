import Foundation
import Testing
@testable import ClubhouseTransport

@Suite("Detailed performance privacy and staging", .serialized)
struct DetailedPerformanceTests {
    private let admission = AnnexDetailedPerformanceAdmissionState()
    private let fixtures = ["DISTINCTIVE_CHAT_CONTENT_7429", "DISTINCTIVE_TOOL_OUTPUT_8591", "user_private_1297",
        "host_private_7503", "project_private_5219", "agent_private_7781", "/private/distinctive/file.secret",
        "https://distinctive.invalid/private", "TOKEN_DO_NOT_LOG_2251", "RAW_ERROR_DO_NOT_LOG_5383"]
    private func record(_ payload: AnnexDetailedPerformanceRecord.Payload) -> AnnexDetailedPerformanceRecord {
        .init(session: .random(), captureGeneration: .random(), relativeMicroseconds: 250,
              payload: payload, chat: .init(salt: Data(repeating: 19, count: 32), host: fixtures[3], project: fixtures[4], agent: fixtures[5]), screen: .chat)
    }
    @Test func distinctiveInputsNeverEnterClosedRecordOrExport() throws {
        let build = AnnexDetailedPerformanceRecord.Build(version: fixtures[6], build: fixtures[8], configuration: .unknown)
        var values = [record(.lifecycle(.captureStarted, build))]
        for fixture in fixtures {
            values.append(record(.update(.init(kind: .init(wireKind: fixture), event: .init(wireKind: fixture), bytes: 1_700_000))))
        }
        var transform = AnnexDiagnosticsExportTransform(origin: 0)
        for value in values {
            let stored = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
            let exported = String(decoding: try JSONEncoder().encode(transform.transform(value)), as: UTF8.self)
            for fixture in fixtures { #expect(!stored.contains(fixture)); #expect(!exported.contains(fixture)) }
            #expect(!exported.contains("uptime")); #expect(!exported.contains("unixMilliseconds"))
            #expect(!exported.contains("captureGeneration")); #expect(!exported.contains("receipt"))
        }
        #expect(build.major == 0 && build.minor == 0 && build.patch == 0 && build.number == 0)
    }
    @Test func compactUpdatePreservesEveryFieldAndRejectsMalformedArrays() throws {
        var mint = AnnexDiagnosticsLocalCorrelation.Mint()
        let positions: [AnnexDetailedPerformanceRecord.ChunkPosition] = [.notChunk, .untrackedChunk, .firstAfterObservedTurnStart, .firstObservedChunk, .laterChunk]
        let kinds: [AnnexDetailedPerformanceRecord.UpdateKind] = [.snapshot, .chatEvent, .status, .catalog, .grant, .network, .other]
        for (index, kind) in kinds.enumerated() {
            var update = AnnexDetailedPerformanceRecord.Update(kind: kind, event: .toolOutput, receipt: mint.next(),
                bytes: 1_700_001, decodeMicroseconds: 17, queueMicroseconds: 31, elapsedMicroseconds: 9_301)
            update.projection.add(nanoseconds: 2_001_000); update.projection.add(nanoseconds: 3_007_000)
            update.application.add(nanoseconds: 7_009_000)
            update.projectionObservation = .measured; update.applicationObservation = .measured
            update.applicationExpected = true; update.chunkPosition = positions[index % positions.count]
            let encoded = try JSONEncoder().encode(update)
            let decoded = try JSONDecoder().decode(AnnexDetailedPerformanceRecord.Update.self, from: encoded)
            #expect(decoded.kind == update.kind && decoded.event == update.event && decoded.receipt == update.receipt)
            #expect(decoded.bytes == update.bytes && decoded.decodeMicroseconds == 17 && decoded.queueMicroseconds == 31 && decoded.elapsedMicroseconds == 9_301)
            #expect(decoded.projection.count == 2 && decoded.projection.totalMicroseconds == 5_008 && decoded.projection.maxMicroseconds == 3_007)
            #expect(decoded.application.count == 1 && decoded.application.totalMicroseconds == 7_009 && decoded.application.maxMicroseconds == 7_009)
            #expect(decoded.projectionObservation == .measured && decoded.applicationObservation == .measured && decoded.applicationExpected)
            #expect(decoded.chunkPosition == update.chunkPosition)
            var array = try #require(try JSONSerialization.jsonObject(with: encoded) as? [Any])
            #expect(array.count == 17)
            array[9] = 5_009
            #expect(throws: (any Error).self) { try JSONDecoder().decode(AnnexDetailedPerformanceRecord.Update.self, from: JSONSerialization.data(withJSONObject: array)) }
            array.removeLast()
            #expect(throws: (any Error).self) { try JSONDecoder().decode(AnnexDetailedPerformanceRecord.Update.self, from: JSONSerialization.data(withJSONObject: array)) }
        }
    }
    @Test func everyPayloadRejectsFreeStringDataURLAndErrorStorage() throws {
        func inspect(_ value: Any) {
            #expect(!(value is String)); #expect(!(value is Data)); #expect(!(value is URL)); #expect(!(value is any Error))
            // Raw-value enums have no stored String child; an associated String
            // or a future free-form struct field does, and fails this regression.
            for child in Mirror(reflecting: value).children { inspect(child.value) }
        }
        let base = AnnexPerformanceRecord()
        let payloads: [AnnexDetailedPerformanceRecord.Payload] = [
            .lifecycle(.captureStarted, .init(version: "1.2.3", build: "4", configuration: .debug)),
            .update(.init(kind: .snapshot)), .work(.init(.snapshotApply, elapsedMicroseconds: 1)),
            .network(.init(endpoint: .socket, phase: .started)), .refresh(.init(.safety, .scheduled)),
            .stall(.init(.init(milliseconds: 150, screen: .chat), activity: .unknown)), .interval(base),
            .resources(.init()), .frames(.init()), .interaction(.init(.typing)), .overflow(.init()),
            .presentation(.init(.keyboardBegin))]
        var transform = AnnexDiagnosticsExportTransform(origin: 0)
        for payload in payloads { let value = record(payload); inspect(value); inspect(try transform.transform(value)) }
        inspect(AnnexDiagnosticsExportLine.header(.init(origin: 60_000, end: 61_000)))
    }
    @Test func sharedChatAliasesSeparateSessionNamespaceAndRotatePerExport() throws {
        var base = AnnexPerformanceRecord(at: Date(timeIntervalSince1970: 100))
        base.chat = .init(salt: Data(repeating: 19, count: 32), host: fixtures[3], project: fixtures[4], agent: fixtures[5])
        var deep = record(.interval(base)); deep.unixMilliseconds = 100_025; deep.sequence = 999_999
        // Even the same private numeric value in the session/chat fields must use
        // separate namespaces after export.
        deep.session = try #require(base.chat)
        var first = AnnexDiagnosticsExportTransform(origin: 100_000)
        let exportedBase = try first.transform(base), exportedDeep = try first.transform(deep)
        #expect(exportedBase.chat == exportedDeep.chat)
        #expect(try JSONEncoder().encode(exportedDeep.session) != JSONEncoder().encode(exportedDeep.chat))
        #expect(exportedBase.sequence == 1 && exportedDeep.sequence == 2)
        #expect(exportedBase.millisecondsSinceStart == 0 && exportedDeep.millisecondsSinceStart == 25)
        var second = AnnexDiagnosticsExportTransform(origin: 100_000)
        let other = try second.transform(deep)
        #expect(other.chat != exportedDeep.chat && other.session != exportedDeep.session)
    }
    @Test func localReceiptNeverEntersWireAndDecodeDoesNotIncludeAdmissionDelay() throws {
        admission.setActive(true)
        defer { admission.setActive(false) }
        let receipt = try #require(admission.receipt(bytes: 42, receivedNanoseconds: 100, decodedNanoseconds: 500))
        #expect(receipt.decodeNanoseconds == 400)
        #expect(admission.isCurrent(receipt))
        admission.configure(session: .random(), generation: .random(), originNanoseconds: DispatchTime.now().uptimeNanoseconds)
        #expect(!admission.isCurrent(receipt))
        var envelope = AnnexEnvelope(type: "snapshot")
        envelope.performanceReceipt = receipt
        let encoded = String(decoding: try JSONEncoder().encode(envelope), as: UTF8.self)
        for name in ["performanceReceipt", "receivedNanoseconds", "decodeNanoseconds", "ordinal"] { #expect(!encoded.contains(name)) }
        #expect(try JSONDecoder().decode(AnnexEnvelope.self, from: Data(encoded.utf8)).performanceReceipt == nil)
    }
    @Test func localCorrelationsJoinWithinExportOnly() throws {
        admission.setActive(true)
        defer { admission.setActive(false) }
        let receipt = try #require(admission.receipt(bytes: 42, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds))
        let update = record(.update(.init(kind: .chatEvent, receipt: receipt.ordinal)))
        var work = record(.work(.init(.wireProjection, receipt: receipt.ordinal, elapsedMicroseconds: 55)))
        work.session = update.session
        var first = AnnexDiagnosticsExportTransform(origin: 0)
        guard case .update(let a) = try first.transform(update).payload,
              case .work(let b) = try first.transform(work).payload else { Issue.record("Wrong fixed payload case"); return }
        #expect(a.correlation != nil && a.correlation == b.correlation)
        var presentation = record(.presentation(.init(.firstStreamCallback, receipt: receipt.ordinal, elapsedMicroseconds: 150_000, observation: .measured)))
        presentation.session = update.session
        var stall = record(.stall(.init(.init(milliseconds: 150, screen: .chat), activity: .unknown,
            observedTrigger: .firstStreamChunk, triggerReceipt: receipt.ordinal)))
        stall.session = update.session
        guard case .presentation(let p) = try first.transform(presentation).payload,
              case .stall(let s) = try first.transform(stall).payload else { Issue.record("Wrong fixed timing payload case"); return }
        #expect(p.correlation == a.correlation && s.correlation == a.correlation)
        #expect(s.observedTrigger == .firstStreamChunk)
        var second = AnnexDiagnosticsExportTransform(origin: 0)
        guard case .update(let c) = try second.transform(update).payload else { Issue.record("Wrong fixed payload case"); return }
        #expect(c.correlation != a.correlation)
    }
    @Test func closedSchemaAndArrayLimitsFailExplicitly() throws {
        var unsupported = record(.frames(.init())); unsupported.schema = 9_999
        var transform = AnnexDiagnosticsExportTransform(origin: 0)
        #expect(throws: AnnexDiagnosticsFailure.unsupportedSchema) { try transform.transform(unsupported) }
        var base = AnnexPerformanceRecord(); base.redraws.append(0)
        #expect(throws: AnnexDiagnosticsFailure.corrupt) { try transform.transform(base) }
        let header = AnnexDiagnosticsExportHeader(origin: 1_234_567, end: 1_300_000)
        #expect(header.startMinuteMilliseconds == 1_200_000 && header.retainedMilliseconds == 65_433)
    }
    @Test func aliasCapsFailWithoutEvictingOrReassigningEarlierJoins() throws {
        let common = AnnexPerformanceRecord.ChatID.random()
        var transform = AnnexDiagnosticsExportTransform(origin: 0)
        let first = try transform.transform(AnnexPerformanceRecord(chat: common))
        for _ in 1..<512 { _ = try transform.transform(AnnexPerformanceRecord(chat: .random())) }
        #expect(throws: AnnexDiagnosticsFailure.tooManyLabels) { try transform.transform(AnnexPerformanceRecord(chat: .random())) }
        #expect(try transform.transform(AnnexPerformanceRecord(chat: common)).chat == first.chat)
        var sessions = AnnexDiagnosticsExportTransform(origin: 0)
        var retained = record(.frames(.init())); retained.chat = nil
        let initial = try sessions.transform(retained)
        for _ in 1..<256 { var next = record(.frames(.init())); next.chat = nil; _ = try sessions.transform(next) }
        var overflow = record(.frames(.init())); overflow.chat = nil
        #expect(throws: AnnexDiagnosticsFailure.tooManyLabels) { try sessions.transform(overflow) }
        #expect(try sessions.transform(retained).session == initial.session)
    }
    @Test func stagingIsBoundedAndEvictsCoalescedBeforeWaveMarkers() {
        var buffer = AnnexDetailedPerformanceBuffer()
        for _ in 0..<256 { buffer.insert(record(.frames(.init()))) }
        #expect(buffer.count <= 256 && buffer.pendingBytes <= 512 * 1_024)
        buffer.insert(record(.refresh(.init(.safety, .scheduled, delayMilliseconds: 12_000))))
        buffer.insert(record(.network(.init(endpoint: .socket, phase: .scheduled))))
        buffer.insert(record(.stall(.init(.init(milliseconds: 150, screen: .chat), activity: .unknown))))
        let captured = buffer.take()
        #expect(captured.dropped.coalesced > 0 && captured.dropped.critical == 0)
        #expect(captured.records.filter { if case .refresh = $0.payload { true } else { false } }.count == 1)
        #expect(captured.records.filter { if case .network = $0.payload { true } else { false } }.count == 1)
        #expect(captured.records.filter { if case .stall = $0.payload { true } else { false } }.count == 1)
        #expect(buffer.count == 0 && buffer.pendingBytes == 0 && buffer.dropped.isEmpty)
    }
    @Test func sameUpdatePhasesJoinWithoutAddingOverlappingDurationsAndLatePhaseIsExplicit() throws {
        admission.setActive(true)
        defer { admission.setActive(false) }
        let receipt = try #require(admission.receipt(bytes: 200, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds)).ordinal
        var update = AnnexDetailedPerformanceRecord.Update(kind: .chatEvent, receipt: receipt, elapsedMicroseconds: 500)
        update.projection.add(nanoseconds: 300_000); update.projectionObservation = .measured; update.applicationExpected = true
        var buffer = AnnexDetailedPerformanceBuffer()
        buffer.insert(record(.update(update)))
        let joined = buffer.measuredApplication(receipt: receipt, nanoseconds: 400_000)
        #expect(joined)
        let captured = buffer.take()
        #expect(captured.records.count == 1)
        guard case .update(let merged) = captured.records[0].payload else { Issue.record("Wrong fixed payload case"); return }
        #expect(merged.elapsedMicroseconds == 500)
        #expect(merged.projection.totalMicroseconds == 300 && merged.application.totalMicroseconds == 400)
        #expect(merged.projectionObservation == .measured && merged.applicationObservation == .measured)
        let lateJoin = buffer.measuredApplication(receipt: receipt, nanoseconds: 100_000)
        #expect(!lateJoin, "A drained/dropped update needs an explicit later phase")
        let late = record(.work(.init(.eventApply, receipt: receipt, elapsedMicroseconds: 100, delivery: .latePhase)))
        var transform = AnnexDiagnosticsExportTransform(origin: 0)
        guard case .work(let result) = try transform.transform(late).payload else { Issue.record("Wrong fixed payload case"); return }
        #expect(result.delivery == .latePhase && result.correlation != nil)
    }
    @Test func networkScopesPauseFenceOldGenerationsAndFlattenSensitiveRoutes() throws {
        defer { admission.setActive(false) }
        let origin = DispatchTime.now().uptimeNanoseconds
        admission.configure(session: .random(), generation: .random(), originNanoseconds: origin)
        admission.setActive(true)
        let beforeBackground = try #require(admission.beginNetwork(.catalog))
        admission.setActive(false)
        admission.finishNetwork(beforeBackground, phase: .completed)
        #expect(admission.drainTransport().records.isEmpty)
        admission.configure(session: .random(), generation: .random(), originNanoseconds: origin)
        admission.setActive(true)
        let beforeClear = try #require(admission.beginNetwork(.history))
        admission.configure(session: .random(), generation: .random(), originNanoseconds: origin)
        admission.finishNetwork(beforeClear, phase: .completed)
        #expect(admission.drainTransport().records.isEmpty)
        let routes: [AnnexReadRoute] = [.chatContent(agentID: fixtures[5], mediaRef: nil, filePath: fixtures[6]),
            .chatLink(agentID: fixtures[5], href: fixtures[7]), .gitDiff(projectID: fixtures[4], filePath: fixtures[6], staged: false)]
        for route in routes {
            #expect(route.localPerformanceEndpoint == .other)
            let scope = admission.beginNetwork(route.localPerformanceEndpoint)
            admission.finishNetwork(scope, phase: .completed, bytes: 123)
        }
        let records = admission.drainTransport().records
        #expect(records.count == routes.count)
        for record in records {
            #expect(record.uptimeMicroseconds < 10_000_000)
            let bytes = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
            for fixture in fixtures { #expect(!bytes.contains(fixture)) }
            guard case .network(let value) = record.payload else { Issue.record("Wrong fixed payload case"); continue }
            #expect(value.endpoint == .other && value.bytes == 123 && value.sizeObservation == .measured)
        }
    }
    @Test func combinedMainAndTransportStagingHaveOneCountAndByteBudget() {
        var main = AnnexDetailedPerformanceBuffer(limits: .main)
        var transport = AnnexDetailedPerformanceBuffer(limits: .transport)
        var interval = AnnexPerformanceRecord()
        interval.stalls = (0..<20).map { _ in .init(milliseconds: 150, screen: .chat) }
        for _ in 0..<2_000 {
            main.insert(record(.interval(interval)))
            transport.insert(record(.network(.init(endpoint: .catalog, phase: .completed))))
        }
        #expect(main.count + transport.count <= 256)
        #expect(main.pendingBytes + transport.pendingBytes <= 512 * 1_024)
        #expect(main.pendingBytes <= 448 * 1_024 && transport.pendingBytes <= 64 * 1_024)
        #expect(main.dropped.coalesced > 0 && transport.dropped.critical > 0)
    }
    @Test(arguments: [10, 60]) func measuredHighEntropyStreamRetention(updatesPerSecond: Int) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = AnnexDetailedPerformanceLog(directory: directory)
        let generation = AnnexDiagnosticsCaptureGeneration.random(), session = AnnexPerformanceRecord.ChatID.random()
        let chats = (0..<8).map { _ in AnnexPerformanceRecord.ChatID.random() }
        admission.setActive(true)
        defer { admission.setActive(false) }
        var random = SystemRandomNumberGenerator(), ordinal = 0, modelSecond = 0, offsetMicroseconds = 0
        func item(_ payload: AnnexDetailedPerformanceRecord.Payload, chat: AnnexPerformanceRecord.ChatID? = nil) -> AnnexDetailedPerformanceRecord {
            ordinal += 1
            var value = AnnexDetailedPerformanceRecord(session: session, captureGeneration: generation,
                relativeMicroseconds: UInt64(modelSecond * 1_000_000 + offsetMicroseconds), payload: payload, chat: chat, screen: .chat, agentKind: .durable, provider: .codex)
            value.unixMilliseconds = 1_800_000_000_000 + Int64(modelSecond * 1_000 + offsetMicroseconds / 1_000)
            return value
        }
        // Fifteen minutes; the full-ring test fills and rotates the real 16 MiB ring.
        let seconds = 900
        var totalWritten = 0
        var previousSizes = Array(repeating: 0, count: AnnexDetailedPerformanceLog.segments)
        var frames = AnnexDetailedPerformanceRecord.Frames()
        var typing = AnnexDetailedPerformanceRecord.InputLatency(.typing)
        var scroll = AnnexDetailedPerformanceRecord.InputLatency(.scroll)
        for second in 0..<seconds {
            modelSecond = second; offsetMicroseconds = 0
            var batch: [AnnexDetailedPerformanceRecord] = []
            for index in 0..<updatesPerSecond {
                offsetMicroseconds = index * 1_000_000 / updatesPerSecond
                let receipt = try #require(admission.receipt(bytes: 0, receivedNanoseconds: DispatchTime.now().uptimeNanoseconds)).ordinal
                let chat = chats[Int.random(in: 0..<chats.count, using: &random)]
                let event: AnnexPerformanceRecord.Event = index % 10 == 0 ? .toolOutput : .textDelta
                var update = AnnexDetailedPerformanceRecord.Update(kind: .chatEvent, event: event, receipt: receipt,
                    bytes: UInt64.random(in: 50...8_192, using: &random), decodeMicroseconds: UInt64.random(in: 10...250, using: &random),
                    queueMicroseconds: UInt64.random(in: 0...2_000, using: &random))
                let projection = UInt64.random(in: 10...4_000, using: &random)
                update.elapsedMicroseconds = projection + UInt64.random(in: 10...500, using: &random)
                update.projection.add(nanoseconds: projection * 1_000); update.projectionObservation = .measured
                update.application.add(nanoseconds: UInt64.random(in: 10...4_000, using: &random) * 1_000)
                update.applicationObservation = .measured; update.applicationExpected = true
                batch.append(item(.update(update), chat: chat))
            }
            offsetMicroseconds = 999_000
            if second % 12 == 0 {
                batch.append(item(.update(.init(kind: .snapshot, bytes: UInt64.random(in: 1_500_000...1_900_000, using: &random),
                    decodeMicroseconds: UInt64.random(in: 3_000...20_000, using: &random), elapsedMicroseconds: UInt64.random(in: 2_000...50_000, using: &random)))))
                batch.append(item(.work(.init(.catalogRebuild, elapsedMicroseconds: UInt64.random(in: 1_000...10_000, using: &random)))))
            }
            if second % 30 == 0 {
                batch.append(item(.refresh(.init(.safety, .scheduled, delayMilliseconds: 30_000))))
                batch.append(item(.refresh(.init(.fullCatalog, .started))))
            }
            var resources = AnnexDetailedPerformanceRecord.Resources()
            resources.residentBytes = UInt64.random(in: 100_000_000...500_000_000, using: &random)
            resources.physicalFootprintBytes = UInt64.random(in: 100_000_000...500_000_000, using: &random)
            resources.mainThreadMicroseconds = UInt64.random(in: 200_000...450_000, using: &random)
            resources.userMicroseconds = resources.mainThreadMicroseconds + UInt64.random(in: 10_000...150_000, using: &random)
            resources.systemMicroseconds = UInt64.random(in: 1_000...20_000, using: &random)
            resources.elapsedMicroseconds = 1_000_000
            resources.cpuObservation = .measured; resources.memoryObservation = .measured
            batch.append(item(.resources(resources)))
            for _ in 0..<60 { frames.add(gapMicroseconds: UInt64.random(in: 15_000...20_000, using: &random), expectedMicroseconds: 16_667) }
            if second % 5 < 2 {
                var input = AnnexDetailedPerformanceRecord.InputLatency(second % 2 == 0 ? .typing : .scroll)
                for _ in 0..<10 { input.add(microseconds: UInt64.random(in: 5_000...80_000, using: &random), coalesced: UInt64.random(in: 0...3, using: &random)) }
                if input.kind == .typing {
                    typing.count += input.count; typing.totalMicroseconds += input.totalMicroseconds
                    typing.maxMicroseconds = max(typing.maxMicroseconds, input.maxMicroseconds); typing.coalescedInputs += input.coalescedInputs
                } else {
                    scroll.count += input.count; scroll.totalMicroseconds += input.totalMicroseconds
                    scroll.maxMicroseconds = max(scroll.maxMicroseconds, input.maxMicroseconds); scroll.coalescedInputs += input.coalescedInputs
                }
            }
            if second % 10 == 9 {
                batch.append(item(.frames(frames))); frames = .init()
                if typing.count > 0 { batch.append(item(.interaction(typing))); typing = .init(.typing) }
                if scroll.count > 0 { batch.append(item(.interaction(scroll))); scroll = .init(.scroll) }
            }
            if second % 10 == 0 {
                var interval = AnnexPerformanceRecord()
                interval.unixMilliseconds = 1_800_000_000_000 + Int64(second * 1_000)
                interval.intervalMilliseconds = 10_000; interval.state.streaming = true; interval.state.mountedRows = 64
                interval.redraws = (0..<4).map { _ in Int.random(in: 10...600, using: &random) }
                interval.state.transcriptItems = 2_000 + second; interval.state.transcriptBytes = 1_000_000 + second * 500
                batch.append(item(.interval(interval)))
            }
            try await writer.append(batch, epoch: 0)
            for index in previousSizes.indices {
                let path = directory.appendingPathComponent("timeline-\(index).bin")
                var size = 0
                if FileManager.default.fileExists(atPath: path.path) { size = try #require(try path.resourceValues(forKeys: [.fileSizeKey]).fileSize) }
                totalWritten += size >= previousSizes[index] ? size - previousSizes[index] : size
                previousSizes[index] = size
            }
        }
        var stored = 0, decoded = 0, firstOrdinal = UInt64.max
        var oldest: Int64 = .max, newest: Int64 = 0
        for index in 0..<AnnexDetailedPerformanceLog.segments {
            let path = directory.appendingPathComponent("timeline-\(index).bin")
            guard let bytes = try? Data(contentsOf: path) else { continue }
            stored += bytes.count
            let handle = try FileHandle(forReadingFrom: path)
            var offset: UInt64 = 0
            while let header = try AnnexDiagnosticsChunkCodec.header(handle: handle, offset: offset, limit: UInt64(bytes.count), kind: .stored) {
                decoded += header.decodedBytes; offset = header.endOffset
                firstOrdinal = min(firstOrdinal, header.firstOrdinal)
                let bounds = try #require(header.bounds)
                oldest = min(oldest, bounds.firstMilliseconds); newest = max(newest, bounds.lastMilliseconds)
            }
            try handle.close()
        }
        #expect(stored > 0 && decoded > stored && stored <= 16 * 1_024 * 1_024)
        #expect(totalWritten >= stored)
        let actualRetainedMinutes = Double(newest - oldest) / 60_000
        #expect(firstOrdinal == 1 && actualRetainedMinutes > 14.9)
        // One of the eight segments may just have been cleared, so only seven are sure to hold older records.
        if updatesPerSecond == 10 { #expect(stored * 8 < 14 * 1_024 * 1_024, "Two hours at this rate must fit in the ring") }
        let bytesPerSecond = Double(totalWritten) / Double(seconds)
        print("PERF_DEEP_RETENTION updatesPerSecond=\(updatesPerSecond) modeledSeconds=\(seconds) records=\(ordinal) firstRetainedOrdinal=\(firstOrdinal) actualRetainedMinutes=\(actualRetainedMinutes) totalWrittenBytes=\(totalWritten) storedBytes=\(stored) decodedBytes=\(decoded) bytesPerSecond=\(bytesPerSecond) minutesAt4MiB=\(Double(4 * 1_024 * 1_024) / bytesPerSecond / 60) minutesAt16MiB=\(Double(16 * 1_024 * 1_024) / bytesPerSecond / 60)")
    }
}
